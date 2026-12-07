"""Decode one static image and write its bounded preview. Invoked by Images.Store."""
import errno
import io
import json
import os
import resource
import signal
import sys
import warnings
from pathlib import Path
from tempfile import TemporaryDirectory

# Decoders can emit diagnostics with input metadata. Only stdout's fixed JSON
# schema and the exit code cross the boundary into the gateway.
with open(os.devnull, "wb") as sink:
    os.dup2(sink.fileno(), 2)
signal.alarm(30)
resource.setrlimit(resource.RLIMIT_CPU, (20, 25))
resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
if sys.platform.startswith("linux"):
    resource.setrlimit(resource.RLIMIT_AS, (1024**3, 1024**3))

try:
    from PIL import Image, features
except ImportError:
    sys.exit(5)

FORMATS = ("PNG", "JPEG", "WEBP")


def decode(source, preview, pixel_limit, encoded_limit):
    Image.MAX_IMAGE_PIXELS = pixel_limit
    warnings.simplefilter("error", Image.DecompressionBombWarning)
    with Image.open(source, formats=FORMATS) as im:
        if getattr(im, "n_frames", 1) != 1 or im.get_format_mimetype() == "image/apng":
            return 2
        width, height = im.size
        if width * height > pixel_limit:
            return 3
        mime = Image.MIME[im.format]
        im.verify()

    # verify() covers container checks. load() exercises the actual pixel decoder.
    with Image.open(source, formats=FORMATS) as im:
        im.load()
        alpha = "A" in im.getbands() or "transparency" in im.info
        converted = im.convert("RGBA" if alpha else "RGB")
        transparent = alpha and converted.getextrema()[3][0] < 255
        converted.thumbnail((1024, 1024), Image.Resampling.LANCZOS)
        converted.info.clear()

    fmt = "PNG" if alpha else "JPEG"
    while True:
        buffer = io.BytesIO()
        converted.save(buffer, format=fmt)
        size = buffer.tell()
        if 4 * ((size + 2) // 3) <= encoded_limit:
            break
        if converted.size == (1, 1):
            # Very small JPEGs have a larger header than the equivalent PNG.
            if fmt == "JPEG":
                fmt = "PNG"
                continue
            return 3
        converted.thumbnail(tuple(max(1, n // 2) for n in converted.size))

    with open(preview, "xb") as f:
        f.write(buffer.getbuffer())
        f.flush()
        os.fsync(f.fileno())
    print(json.dumps({
        "mime_type": mime, "width": width, "height": height,
        "has_alpha": alpha, "has_transparency": transparent,
        "preview": {"mime_type": Image.MIME[fmt], "width": converted.width,
                    "height": converted.height}
    }))
    return 0


def main():
    if sys.argv[1:2] == ["--self-test"]:
        pixels, budget = map(int, sys.argv[2:]) if len(sys.argv) == 4 else (1024, 4096)
        edge = 2 if pixels >= 4 else 1
        with TemporaryDirectory() as tmp:
            for fmt in FORMATS:
                source = Path(tmp) / fmt
                preview = source.with_suffix(".preview")
                mode = "RGB" if fmt == "JPEG" else "RGBA"
                Image.new(mode, (edge, edge)).save(source, format=fmt)
                status = decode(source, preview, pixels, budget)
                if status != 0:
                    return status
                with Image.open(preview, formats=FORMATS) as im:
                    im.load()
                    if not (1 <= im.width <= edge and 1 <= im.height <= edge):
                        return 2
        return 0
    try:
        if not all(features.check(codec) for codec in ("zlib", "jpg", "webp")):
            return 5
        return decode(sys.argv[1], sys.argv[2], int(sys.argv[3]), int(sys.argv[4]))
    except (Image.DecompressionBombError, Image.DecompressionBombWarning, MemoryError):
        return 3
    except OSError as exc:
        return 4 if exc.errno in (errno.EROFS, errno.EACCES, errno.ENOSPC, errno.EIO,
                                  errno.EDQUOT, errno.ENOENT) else 2
    except (ValueError, TypeError, SyntaxError, IndexError, EOFError, OverflowError):
        return 2


if __name__ == "__main__":
    sys.exit(main())
