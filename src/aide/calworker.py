"""A process that reads iCloud calendar listings for Aide (`icloud._Elsewhere`): pickles in on stdin, out on stdout."""

import logging
import sys

from aide.icloud import serve_listings

if __name__ == "__main__":
    out = sys.stdout.buffer
    sys.stdout = sys.stderr  # stdout is the pipe: anything printed goes to the journal
    logging.basicConfig(level=logging.INFO, stream=sys.stderr, format="calworker %(levelname)s %(name)s: %(message)s")
    serve_listings(sys.stdin.buffer, out)
