# PREBLE_STUB: GPU 数组，仅 sglang 运行时用
def __getattr__(n):
    class _A:
        def __init__(self,*a,**k): pass
        def __call__(self,*a,**k): return _A()
        def __getattr__(self,x): return _A()
        def __iter__(self): return iter([])
    return _A()
