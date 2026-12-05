# PREBLE_STUB: 仅 benchmark 脚本画图用，调度路径不调用。
__version__ = "0.0.0-stub"
def __getattr__(name):
    return _Any()

class _Any:
    def __call__(self, *a, **k): return _Any()
    def __getattr__(self, n): return _Any()
