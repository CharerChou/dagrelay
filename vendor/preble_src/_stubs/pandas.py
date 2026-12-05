# PREBLE_STUB: data_parallel_request_cache.py 仅在 get_model_selection_counts()
# 里用 pandas 做统计打印（第 133-136 行），不参与调度决策。
class _Col:
    def __init__(self, vals): self.vals = vals
    def value_counts(self):
        from collections import Counter
        c = Counter(self.vals)
        class _R:
            def __init__(s, c): s.c = c
            def to_dict(s): return dict(s.c)
        return _R(c)


class DataFrame:
    def __init__(self, data):
        self._cols = {}
        if isinstance(data, dict):
            for k, v in data.items():
                self._cols[k] = list(v) if not isinstance(v, str) else [v]
        elif data:
            keys = list(data[0].keys())
            for k in keys:
                self._cols[k] = [row.get(k) for row in data]

    def drop(self, col, axis=1, inplace=False):
        self._cols.pop(col, None)
        return None if inplace else self

    def __getitem__(self, k):
        return _Col(self._cols.get(k, []))
