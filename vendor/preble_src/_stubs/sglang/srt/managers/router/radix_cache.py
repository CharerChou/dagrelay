# PREBLE_STUB: global_lru_cache.py 只 import 了 EvictionData 这一个名字。
# 上游 sglang 里它是个承载"被淘汰节点的信息"的数据类；我们的路径
# 不跑 sglang 的 radix 实现（前缀命中由 preble 自己的 LPRadixCache 计算），
# 因此给一个宽松的构造器即可。
class EvictionData:
    def __init__(self, *args, **kwargs):
        self.args = args
        for k, v in kwargs.items():
            setattr(self, k, v)

    def __repr__(self):
        return f"EvictionData(args={len(self.args)})"
