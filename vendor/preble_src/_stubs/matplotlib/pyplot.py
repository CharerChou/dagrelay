def __getattr__(name):
    class _P:
        def __call__(self, *a, **k): return _P()
        def __getattr__(self, n): return _P()
    return _P()
