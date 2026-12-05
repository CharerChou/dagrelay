#!/usr/bin/env python3
import os
import sys
_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
if _ROOT not in sys.path:
    sys.path.insert(0, _ROOT)
from workflow.engine import main  # noqa: E402
if __name__ == "__main__":
    sys.exit(main())
