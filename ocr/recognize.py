#!/usr/bin/env python3
"""Recognize handwriting in a Write .svgz sketch with TrOCR.

Reads a gzipped (or plain) SVG from stdin, strips the page template (paper,
ruling, margins, background images) and highlighter strokes, renders what is
left to a white-background PNG, splits it into text lines by ink projection,
and runs TrOCR line by line.
Prints one JSON object to stdout: {"lines": [...], "engine": ..., "device": ...}.

Usage:
    recognize.py [--model ID] [--device auto|cuda|cpu] < sketch.svgz
    recognize.py --serve [--model ID] [--device auto|cuda|cpu]
"""

import argparse
import base64
import contextlib
import gzip
import io
import json
import re
import sys
import xml.etree.ElementTree as ET

import cairosvg
import numpy as np
import torch
from PIL import Image
from transformers import TrOCRProcessor, VisionEncoderDecoderModel

DEFAULT_MODEL = "microsoft/trocr-base-handwritten"
RENDER_WIDTH = 1654  # roughly A5-at-150dpi; keeps stroke thickness readable
INK_THRESHOLD = 200  # grayscale value below which a pixel counts as ink
MIN_GAP_ROWS = 12  # blank rows that separate two text lines
MIN_LINE_ROWS = 8  # ignore ink bands thinner than this (dots, noise)
PAD = 16
HIGHLIGHTER_MAX_OPACITY = 0.6  # wide strokes more transparent than this are highlighter
HIGHLIGHTER_MIN_WIDTH = 10.0

SVG_NS = "http://www.w3.org/2000/svg"
ET.register_namespace("", SVG_NS)
ET.register_namespace("xlink", "http://www.w3.org/1999/xlink")


def read_svg(raw: bytes) -> str:
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    return raw.decode("utf-8")


def _tag(el) -> str:
    return el.tag.rsplit("}", 1)[-1]


def _is_template(el) -> bool:
    """Paper, ruling/grid/dots, margins, the document backdrop and background images."""
    classes = (el.get("class") or "").split()
    return (
        "ruleline" in classes
        or "pagerect" in classes
        or el.get("id") == "write-doc-background"
        or _tag(el) == "image"
    )


_NUM_RE = re.compile(r"[+-]?(?:\d+\.\d*|\.\d+|\d+)")


def _is_highlighter(el) -> bool:
    if _tag(el) != "path":
        return False
    classes = (el.get("class") or "").split()
    if "write-highlighter" in classes:
        return True
    try:
        opacity = float(el.get("stroke-opacity", "1"))
        width = float(el.get("stroke-width", "0"))
    except ValueError:
        return False
    return opacity < HIGHLIGHTER_MAX_OPACITY and width >= HIGHLIGHTER_MIN_WIDTH


def _prune(el) -> None:
    for child in list(el):
        if _is_template(child) or _is_highlighter(child):
            el.remove(child)
        else:
            _prune(child)


def _length(value: str | None) -> float | None:
    try:
        return float((value or "").removesuffix("px"))
    except ValueError:
        return None


def _estimate_paths_bbox(root) -> tuple[float, float, float, float] | None:
    """Compute an approximate (x, y, w, h) bounding box from absolute <path d='...'> coordinates."""
    xs: list[float] = []
    ys: list[float] = []
    for el in root.iter():
        if _tag(el) != "path":
            continue
        d = el.get("d") or ""
        nums = [float(m.group(0)) for m in _NUM_RE.finditer(d)]
        # Write serializes absolute M/L/C/Q/A coordinates; pair coordinates safely for M/L/Q/C
        if len(nums) >= 2:
            xs.extend(nums[0::2])
            ys.extend(nums[1::2])
    if not xs or not ys:
        return None
    pad = 24.0
    min_x, max_x = min(xs) - pad, max(xs) + pad
    min_y, max_y = min(ys) - pad, max(ys) + pad
    w = max(64.0, max_x - min_x)
    h = max(48.0, max_y - min_y)
    return min_x, min_y, w, h


def strip_template(svg_text: str) -> str:
    """Return the SVG with only the user's pen strokes, cropped to the page or selection.

    The page template would otherwise be rendered as ink: dotted or grid ruling
    is dark enough to make every row of the image look written on.
    """
    root = ET.fromstring(svg_text)
    if _tag(root) != "svg":
        wrapper = ET.Element(f"{{{SVG_NS}}}svg")
        wrapper.append(root)
        root = wrapper
    _prune(root)

    # The document root has no size of its own; frame it on the page so the
    # grey backdrop around the page falls outside the render, or frame on the
    # path bounding box for Lasso selection <g> fragments.
    page = next((el for el in root.iter() if "write-page" in (el.get("class") or "").split()), None)
    if page is not None:
        x, y = _length(page.get("x")) or 0.0, _length(page.get("y")) or 0.0
        w, h = _length(page.get("width")), _length(page.get("height"))
        if w and h:
            root.set("width", f"{w}px")
            root.set("height", f"{h}px")
            root.set("viewBox", f"{x} {y} {w} {h}")
    elif not root.get("viewBox"):
        bbox = _estimate_paths_bbox(root)
        if bbox is not None:
            bx, by, bw, bh = bbox
            root.set("width", f"{bw}px")
            root.set("height", f"{bh}px")
            root.set("viewBox", f"{bx} {by} {bw} {bh}")
    return ET.tostring(root, encoding="unicode")


def render_png(svg_text: str) -> Image.Image:
    png = cairosvg.svg2png(
        bytestring=strip_template(svg_text).encode("utf-8"),
        output_width=RENDER_WIDTH,
        background_color="white",
    )
    return Image.open(io.BytesIO(png)).convert("L")


def split_lines(page: Image.Image) -> list[Image.Image]:
    """Cut a grayscale page into tight text-line crops."""
    ink = np.asarray(page) < INK_THRESHOLD
    row_has_ink = ink.any(axis=1)

    bands = []
    start = None
    blank_run = 0
    for y, has in enumerate(row_has_ink):
        if has:
            if start is None:
                start = y
            blank_run = 0
        elif start is not None:
            blank_run += 1
            if blank_run >= MIN_GAP_ROWS:
                bands.append((start, y - blank_run + 1))
                start = None
                blank_run = 0
    if start is not None:
        bands.append((start, len(row_has_ink)))

    crops = []
    for top, bottom in bands:
        if bottom - top < MIN_LINE_ROWS:
            continue
        cols = np.flatnonzero(ink[top:bottom].any(axis=0))
        left = max(0, int(cols[0]) - PAD)
        right = min(page.width, int(cols[-1]) + 1 + PAD)
        box = (left, max(0, top - PAD), right, min(page.height, bottom + PAD))
        # TrOCR expects RGB; a single channel is replicated by the processor.
        crops.append(page.crop(box).convert("RGB"))
    return crops


def pick_device(requested: str) -> str:
    if requested == "auto":
        return "cuda" if torch.cuda.is_available() else "cpu"
    if requested == "cuda" and not torch.cuda.is_available():
        raise SystemExit("--device cuda requested but no CUDA device is available")
    return requested


def load_model(model_id: str, device: str):
    """Load TrOCR processor and model once on the target device."""
    with contextlib.redirect_stdout(sys.stderr):
        processor = TrOCRProcessor.from_pretrained(model_id)
        model = VisionEncoderDecoderModel.from_pretrained(model_id).to(device)
        model.eval()
    return processor, model


def recognize_lines_with_model(crops, processor, model, device: str) -> list[str]:
    texts = []
    with torch.inference_mode():
        for crop in crops:
            pixel_values = processor(images=crop, return_tensors="pt").pixel_values.to(device)
            ids = model.generate(pixel_values, max_new_tokens=96)
            text = processor.batch_decode(ids, skip_special_tokens=True)[0].strip()
            if text:
                texts.append(text)
    return texts


def recognize_lines(crops, model_id: str, device: str) -> list[str]:
    processor, model = load_model(model_id, device)
    return recognize_lines_with_model(crops, processor, model, device)


def _extract_request_svg(req: dict) -> str:
    if req.get("svg_xml") is not None:
        val = req["svg_xml"]
        return val.decode("utf-8") if isinstance(val, bytes) else str(val)
    if req.get("svg_base64") is not None:
        raw = base64.b64decode(req["svg_base64"])
        return read_svg(raw)
    if req.get("svg_path") is not None:
        with open(req["svg_path"], "rb") as fh:
            return read_svg(fh.read())
    raise ValueError("Request must contain svg_base64, svg_xml, svg_path, or ping")


def serve_loop(model_id: str, device: str) -> int:
    """Keep TrOCR warm in memory and process JSON-line requests from stdin."""
    processor, model = load_model(model_id, device)
    engine = f"trocr:{model_id}"

    for raw_line in sys.stdin:
        line = raw_line.strip()
        if not line:
            continue
        req_id = None
        try:
            req = json.loads(line)
            if not isinstance(req, dict):
                raise ValueError("JSON request must be an object")
            req_id = req.get("id")
            if req.get("ping"):
                resp = {
                    "pong": True,
                    "lines": [],
                    "text": "",
                    "engine": engine,
                    "device": device,
                }
            else:
                svg_text = _extract_request_svg(req)
                page = render_png(svg_text)
                crops = split_lines(page)
                lines = (
                    recognize_lines_with_model(crops, processor, model, device)
                    if crops
                    else []
                )
                resp = {
                    "lines": lines,
                    "text": "\n".join(lines),
                    "engine": engine,
                    "device": device,
                }
        except Exception as exc:
            resp = {"error": str(exc), "lines": []}

        if req_id is not None:
            resp["id"] = req_id
        sys.stdout.write(json.dumps(resp, ensure_ascii=False) + "\n")
        sys.stdout.flush()
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--device", default="auto", choices=["auto", "cuda", "cpu"])
    parser.add_argument("--serve", action="store_true", help="Run persistent JSON-lines daemon on stdin/stdout")
    args = parser.parse_args()

    device = pick_device(args.device)
    if args.serve:
        return serve_loop(args.model, device)

    svg_text = read_svg(sys.stdin.buffer.read())
    page = render_png(svg_text)
    crops = split_lines(page)
    lines = recognize_lines(crops, args.model, device) if crops else []

    json.dump(
        {"lines": lines, "engine": f"trocr:{args.model}", "device": device},
        sys.stdout,
        ensure_ascii=False,
    )
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
