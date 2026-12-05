# PREBLE_STUB: server.py 只在 __main__ 里用 fire.Fire({...}) 做 CLI 分发。
# 我们通过 start_server() 程序化启动，因此这里只需要一个不报错的占位实现。
def Fire(*a, **k):
    return None
