# -*- coding: utf-8 -*-
"""给 RG/CG 用的极简数据集：从 fe_root/examples/AgentScope 的 jsonl 读题。

Ceres 自带的 AgentscopeDataset 只支持 gsm8k/mmlu 且内部有 bug，
论文的 RG(TQ) 与 CG(HE) 需要另外的数据源，这里做一个只满足接口的最小实现。
"""
import json


class JsonlDataset:
    def __init__(self, path, key="question", limit=None):
        self.data_key = key
        self.rows = []
        with open(path, encoding="utf-8") as f:
            for line in f:
                line = line.strip()
                if line:
                    self.rows.append(json.loads(line))
        if limit:
            self.rows = self.rows[:limit]
        if not self.rows:
            raise ValueError(f"empty dataset: {path}")
        self.i = 0

    def cache_data(self):
        """Frontend.__init__ 会调用一次；数据已在构造时读入，这里空实现。"""
        return None

    def get_data_by_service_name(self, service_name, batch_size=1):
        row = self.rows[self.i % len(self.rows)]
        self.i += 1
        val = row.get(self.data_key) or row.get("question") or row.get("prompt") or row.get("text")
        return {self.data_key: val}
