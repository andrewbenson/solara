import sys
import unicodedata

BIDI_CONTROLS = "\u202a\u202b\u202c\u202d\u202e\u2066\u2067\u2068\u2069"


def safe(text):
    return "".join(c for c in text if c in "\n\t" or not (unicodedata.category(c) == "Cc" or c in BIDI_CONTROLS))


def emit(text):
    if sys.stdout.isatty():
        text = safe(text)
    sys.stdout.write(text if text.endswith("\n") else text + "\n")
