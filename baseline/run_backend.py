# -*- coding: utf-8 -*-
"""Ceres(Kairos) backend 启动器：只做适配与补全，Ceres 源码一行不改。

开关（环境变量）：
  CERES_APP=qa|rg|cg           工作流：QA(动态分支) | RG(顺序) | CG(动态反馈)
  CERES_DISPATCH=memory|rr     派发层：内存感知时间槽（论文）| 轮询（Parrot/Ayo 基线）
  CERES_PRIO=fcfs|topo|kairos  调度层：FCFS | 阶段深度 | 论文式优先级表
  CERES_DEBUG=1                打调试日志
"""
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
import multiprocessing
import os
import json
import time
import urllib.request as _ur

KAFKA = os.environ.get("KAFKA_BOOTSTRAP", "127.0.0.1:9092")
MODEL = os.environ.get("CERES_MODEL", "<MODEL_DIR>")
MAX_SEQS = int(os.environ.get("CERES_MAX_SEQS", "8"))
GPU_UTIL = float(os.environ.get("CERES_GPU_UTIL", "0.85"))
DISPATCH = os.environ.get("CERES_DISPATCH", "memory")
PRIO = os.environ.get("CERES_PRIO", "kairos")
APP = os.environ.get("CERES_APP", "qa")
DEBUG = os.environ.get("CERES_DEBUG", "0") == "1"

# 阶段深度：数值越小越先被服务（剩余段数越少越优先）
DEPTH = {
    "Router": 3, "Researcher": 2, "HistoryAgent": 1, "MathAgent": 1, "Writer": 1,
    "ProductManager": 5, "Architect": 4, "ProjectManager": 3, "Engineer": 2, "QAEngineer": 1,
}

import framework.engine as fe
import time as _tb

# ==== AGENT TIMING PATCH ====
# 目的：把 Ceres agent 的 run 区间拆成
#   ① BaseAgentV2.run 的外壳（写日志）
#   ② _run_impl 里的模型调用
#   ③ 其它
# 只在 CERES_AGENT_TIMING=1 时生效，默认关闭，不影响基线行为。
import atexit as _atexit

if os.environ.get("CERES_AGENT_TIMING") == "1":
    import framework.logger.file_logger as _fl
    import framework.agent.base_agent_v2 as _bav2

    _stats = {"log_calls": 0, "log_secs": 0.0,
              "run_calls": 0, "run_secs": 0.0,
              "gen_calls": 0, "gen_secs": 0.0}
    _PID = os.getpid()

    _orig_log = _fl.FileLogger.log

    def _timed_log(self, message, level="INFO"):
        t0 = _tb.time()
        try:
            return _orig_log(self, message, level)
        finally:
            _stats["log_calls"] += 1
            _stats["log_secs"] += _tb.time() - t0

    _fl.FileLogger.log = _timed_log

    _orig_gen = _bav2.BaseAgentV2.generate

    def _timed_gen(self, prompt, llm_url, metadata):
        t0 = _tb.time()
        try:
            return _orig_gen(self, prompt, llm_url, metadata)
        finally:
            _stats["gen_calls"] += 1
            _stats["gen_secs"] += _tb.time() - t0

    _bav2.BaseAgentV2.generate = _timed_gen

    _orig_run = _bav2.BaseAgentV2.run

    def _timed_run(self, input_data, llm_url, metadata):
        t0 = _tb.time()
        try:
            return _orig_run(self, input_data, llm_url, metadata)
        finally:
            _stats["run_calls"] += 1
            _stats["run_secs"] += _tb.time() - t0

    _bav2.BaseAgentV2.run = _timed_run

    def _dump():
        try:
            with open(f"{_BASE}/e2e/agent_timing.log", "a") as f:
                f.write(f"pid={_PID} " + " ".join(f"{k}={v:.3f}" if isinstance(v, float) else f"{k}={v}"
                                                  for k, v in _stats.items()) + "\n")
        except Exception:
            pass

    _atexit.register(_dump)
    print("[agent-timing] patch installed", flush=True)

fe.VLLM_ENGINE_PATH = f"{_BASE}/runtime/vllm_api_server.py"

# balancer_setting 里这几个是 None（需要 profile 才有），这里给可用值
import framework.balancer.memory_perceptor as _mp
_mp.MAX_TOKENS = int(os.environ.get("CERES_MAX_TOKENS", "521216"))
_mp.Decode_slop = float(os.environ.get("CERES_DECODE_SLOP", "75.0"))
_mp.Bias_factor = 1.0

import framework.balancer.balancer as _bl


class _DefaultDict(dict):
    def __init__(self, d, default):
        super().__init__(d)
        self._default = default

    def __missing__(self, key):
        return self._default


def _priority_table(names, mode):
    if mode == "fcfs":
        return {n: 1 for n in names}
    return {n: DEPTH.get(n, 2) for n in names}


def _load_json_env(var):
    """读 CERES_PRIO_TABLE / CERES_PRED_T_TABLE 指向的 JSON（离线拟合出来的表）。"""
    path = os.environ.get(var, "")
    if not path:
        return {}
    try:
        with open(path, encoding="utf-8") as fh:
            d = json.load(fh)
        return {k: (float(v) if var == "CERES_PRED_T_TABLE" else int(v))
                for k, v in d.items()}
    except Exception as e:  # 表坏了就退回默认，不要因此起不来
        print(f"[warn] cannot load {var}={path}: {e}", flush=True)
        return {}


def _build_prio(names, mode):
    tbl = _load_json_env("CERES_PRIO_TABLE")
    return _DefaultDict(tbl if tbl else _priority_table(names, mode), 2)


def _build_pred(names):
    tbl = _load_json_env("CERES_PRED_T_TABLE")
    if not tbl:
        tbl = {n: float(os.environ.get("CERES_PRED_T", "2.0")) for n in names}
    return _DefaultDict(tbl, 2.0)


# 每个 agent 用独立消费组，避免默认 group 造成反复 rebalance
from framework.message.kafka_message_handler import KafkaMessageHandler as _KMH
_orig_init = _KMH.initialize


def _init(self, bootstrap_servers, consumer_target_name, group_id="default_group"):
    return _orig_init(self, bootstrap_servers, consumer_target_name,
                      group_id=consumer_target_name)


_KMH.initialize = _init


# ---------------------------------------------------------------- 派发器适配
from framework.dispatcher_v2.request_dispatcher_v2 import RequestDispatcherV2 as _RD2


def _handle_message(self, msg):
    """论文 §5.2：同一 agent 内部按"应用级开始时间"排序，而不是本阶段到达时间。"""
    llm_url = self.balancer_url
    msg.add_action_timing("start_run")
    start_time = msg.get_start_timestamp() or time.time()
    metadata = {"agent_name": self.dispatcher_name, "start_time": start_time,
                "msg_id": msg.get_id()}
    result, target_name = self.agent.run(input_data=msg.get_origin_data(),
                                         llm_url=llm_url, metadata=metadata)
    msg.add_action_timing("end_run")
    msg.set_origin_data(data=result)
    self.send(message=msg, target_name=target_name)


_RD2.handle_message = _handle_message

import framework.controller.controller_v2 as cv2
from framework.message import KafkaMessageHandler
from framework.dispatcher_v2 import RequestDispatcherV2


def _start_dispatcher(agent_name, balancer_url, agent_class):
    handler = KafkaMessageHandler()
    handler.initialize(bootstrap_servers=KAFKA, consumer_target_name=agent_name)
    RequestDispatcherV2(dispatcher_name=agent_name, message_handler=handler,
                        balancer_url=balancer_url, agent_class=agent_class).start()


cv2.start_dispatcher = _start_dispatcher


def _launch_all(self):
    self.launch_engines()
    urls = [u for m in self.engine_urls.values() for s in m.values() for u in s]
    for _ in range(240):
        ok = 0
        for u in urls:
            try:
                _ur.urlopen(u.replace("/generate", "/metrics"), timeout=2).read()
                ok += 1
            except Exception:
                pass
        if urls and ok == len(urls):
            print(f"[launcher] engines ready {ok}/{len(urls)}", flush=True)
            break
        time.sleep(1)
    self.launch_all_dispatchers_with_agent()
    self.launch_balancer()
    self.listen_for_exit()


cv2.ControllerV2.launch_all = _launch_all


# ---------------------------------------------------------------- balancer 子进程
def _start_balancer(node_name, llm_urls, agents_use_model, host, port, root_path, balancer_mode):
    # 异构实验：把远程引擎（如本机 3080 经隧道）追加进派发列表
    _extra = os.environ.get("CERES_EXTRA_ENGINES", "").strip()

    # llm_urls 是 {model: {serving_type: [url]}} 的嵌套字典（见 controller_v2.engine_urls）。
    # 原来直接 list(llm_urls) 会得到"模型名列表"，等于把所有引擎都丢掉、只剩 EXTRA，
    # 表现为：[balancer] extra engines: ['<MODEL_DIR>', 'http://...:18010']，
    # 本地 4 台引擎从此再也没被派发过。这里改成按模型/类型逐个展开。
    def _flatten_urls(src):
        out = []
        if isinstance(src, dict):
            for _model, by_type in src.items():
                if isinstance(by_type, dict):
                    for _st, urls in by_type.items():
                        if isinstance(urls, (list, tuple)):
                            out.extend(str(u) for u in urls)
                        elif urls:
                            out.append(str(urls))
                elif isinstance(by_type, (list, tuple)):
                    out.extend(str(u) for u in by_type)
        elif isinstance(src, (list, tuple)):
            out.extend(str(u) for u in src)
        return out

    _local = _flatten_urls(llm_urls)
    if _extra:
        llm_urls = _local + [u.strip() for u in _extra.split(",") if u.strip()]
        print(f"[balancer] engines={len(_local)} local + extra -> {llm_urls}", flush=True)
    else:
        llm_urls = _local
        print(f"[balancer] engines={len(_local)} -> {llm_urls}", flush=True)

    import framework.balancer.memory_perceptor as mp
    mp.MAX_TOKENS = int(os.environ.get("CERES_MAX_TOKENS", "521216"))
    mp.Decode_slop = float(os.environ.get("CERES_DECODE_SLOP", "75.0"))
    mp.Bias_factor = 1.0

    # 补全上游缺失/空实现（不改源码）：
    # 1) Request.get_cumulative_memory_usage 未定义 —— 论文 §6 的 f_i(t)=P_i+k(t-t_i,start)
    # 2) MetricsManager.get_llm_metrics_sync 只有 pass，返回 None
    from framework.balancer.memory_perceptor import Request as _Req

    def _get_cumulative_memory_usage(self, interval_start, tokens_per_interval):
        try:
            idx = self.interval_starts.index(interval_start)
        except ValueError:
            return self.prompt_length
        return self.prompt_length + tokens_per_interval * (idx + 1)

    _Req.get_cumulative_memory_usage = _get_cumulative_memory_usage

    import framework.balancer.balancer as bl
    names = list(agents_use_model.keys())
    bl.PRIORITY_TABLE = _build_prio(names, PRIO)
    bl.PREDICT_TIME_TABLE = _build_pred(names)
    print(f"[balancer] app={APP} dispatch={DISPATCH} prio={PRIO} "
          f"prio_table={dict(bl.PRIORITY_TABLE)} "
          f"pred_table={dict(bl.PREDICT_TIME_TABLE)}", flush=True)

    if DISPATCH == "rr":
        state = {"i": 0}

        def _rr(self, urls, msg_id, prompt_length, predicted_time):
            if not urls:
                return None
            u = urls[state["i"] % len(urls)]
            state["i"] += 1
            return u

        mp.MemoryPerceptorManager.try_add_request = _rr

    # ---- 轻量统计：派发次数 / 门控挡住次数 / 队列深度 / 真正发生重排的次数 ----
    stats = {"dispatch": 0, "gate_blocked": 0, "sort_gt1": 0, "maxq": 0}
    from framework.utils.thread_safe_deque import ThreadSafeDeque as _TSD

    _o_sort = _TSD.sort_priority

    def _sort_stat(self):
        n = len(self)
        if n > stats["maxq"]:
            stats["maxq"] = n
        if n > 1:
            stats["sort_gt1"] += 1
        return _o_sort(self)

    _TSD.sort_priority = _sort_stat

    _o_tam = mp.MemoryPerceptorManager.try_add_request
    _blocked_n = {}

    # 论文 §6 只规定"选预测峰值显存最小的实例"，没规定打平时怎么办。
    # 上游实现是 list.sort 后取第一个 → 同形状请求全压到列表首台（实测 62.5% 集中在一台）。
    # 这里在打平时按"该实例当前跟踪的请求数"做次级排序，避免羊群。
    TIEBREAK = os.environ.get("CERES_TIEBREAK", "load")

    def _tam_tiebreak(self, urls, msg_id, prompt_length, predicted_time):
        available = []
        for llm_url in urls:
            metrics = self.metrics_manager.get_llm_metrics_sync(llm_url)
            if metrics["waiting"] is True:
                continue
            mem_pred = self.mem_pred_instances[llm_url]
            if mem_pred.try_add_request(msg_id, prompt_length, predicted_time):
                load = len(mem_pred.msg_map)
                available.append((llm_url, mem_pred.pred_max_tokens, load))
        if not available:
            return None
        if TIEBREAK == "load":
            available.sort(key=lambda x: (x[1], x[2]))
        else:
            available.sort(key=lambda x: x[1])
        chosen = available[0][0]
        for llm_url, _, _ in available[1:]:
            self.remove_request(msg_id, llm_url)
        return chosen

    def _tam_stat(self, urls, msg_id, prompt_length, predicted_time):
        impl = _tam_tiebreak if (DISPATCH == "memory" and TIEBREAK == "load") else _o_tam
        r = impl(self, urls, msg_id, prompt_length, predicted_time)
        if r is None:
            stats["gate_blocked"] += 1
            # 兜底：上游"装不下就留队列"在预算小于单请求预测占用时会永久卡死（实测 0 派发）。
            # 连续被挡超过 GATE_FALLBACK 轮（循环每轮 0.1s）就退化为派给预测负载最小的实例。
            _blocked_n[msg_id] = _blocked_n.get(msg_id, 0) + 1
            if _blocked_n[msg_id] > int(os.environ.get("CERES_GATE_FALLBACK", "30")) and urls:
                r = min(urls, key=lambda u: self.mem_pred_instances[u].pred_max_tokens)
                stats["forced"] = stats.get("forced", 0) + 1
        else:
            stats["dispatch"] += 1
            _blocked_n.pop(msg_id, None)
        if stats["dispatch"] and stats["dispatch"] % 25 == 0:
            preds = {u.rsplit(":", 1)[-1].split("/")[0]: round(self.mem_pred_instances[u].pred_max_tokens, 1)
                     for u in urls} if urls else {}
            print(f"[bal] dispatched={stats['dispatch']} gate_blocked={stats['gate_blocked']} "
                  f"sort_gt1={stats['sort_gt1']} maxq={stats['maxq']} "
                  f"BUDGET={mp.MAX_TOKENS} preds={preds}", flush=True)
        return r

    mp.MemoryPerceptorManager.try_add_request = _tam_stat

    from framework.balancer.metrics import MetricsManager as _MM

    def _sync(self, llm_url):
        m = self.metrics_instances.get(llm_url)
        if m is None:
            return {"waiting": False, "gpu_cache_usage": 0.0, "num_running": 0.0,
                    "num_waiting": 0.0, "num_swapped": 0.0,
                    "time_in_queue_requests_sum": 0.0}
        return {"waiting": m.num_waiting > 0, "gpu_cache_usage": m.gpu_cache_usage,
                "num_running": m.num_running, "num_waiting": m.num_waiting,
                "num_swapped": m.num_swapped,
                "time_in_queue_requests_sum": m.time_in_queue_requests_sum}

    _MM.get_llm_metrics_sync = _sync

    if DEBUG:
        _orig_gen = bl.LoadBalancerServer._generate

        def _gen_dbg(self, request_dict):
            print(f"[gen] enter keys={list(request_dict.keys())}", flush=True)
            r = _orig_gen(self, request_dict)
            print(f"[gen] ok -> {str(r)[:120]}", flush=True)
            return r

        bl.LoadBalancerServer._generate = _gen_dbg

        _orig_sel = bl.LoadBalancerServer.select_req_and_decide_llm

        def _sel_dbg(self):
            import traceback
            try:
                return _orig_sel(self)
            except Exception:
                with open(f"{_BASE}/sel_crash.txt", "w") as f:
                    f.write(traceback.format_exc())
                print("[sel] CRASH, see sel_crash.txt", flush=True)
                raise

        bl.LoadBalancerServer.select_req_and_decide_llm = _sel_dbg

    srv = bl.LoadBalancerServer(node_name=node_name, llm_urls=llm_urls,
                                agents_use_model=agents_use_model, host=host,
                                port=port, root_path=root_path, mode=balancer_mode)
    import uvicorn
    uvicorn.run(srv.app, host=host, port=port)


cv2.start_balancer = _start_balancer

from framework.controller import ControllerV2
from framework.workflow import Workflow

if APP == "rg":
    from agents_rg import Researcher, Writer
    AGENT_CLASSES = [("Researcher", Researcher), ("Writer", Writer)]
    ENTRY = "Researcher"
    SERVICES = [("answer_question", "Researcher")]
elif APP == "cg":
    from agents_cg import ProductManager, Architect, ProjectManager, Engineer, QAEngineer
    AGENT_CLASSES = [("ProductManager", ProductManager), ("Architect", Architect),
                     ("ProjectManager", ProjectManager), ("Engineer", Engineer),
                     ("QAEngineer", QAEngineer)]
    ENTRY = "ProductManager"
    SERVICES = [("answer_question", "ProductManager")]
elif APP == "mixed":
    # 论文 §7.3 的三类应用共置：10 个 agent 全上，三个入口各开一个 service
    from agents_qa import Router, HistoryAgent, MathAgent
    from agents_rg import Researcher, Writer
    from agents_cg import ProductManager, Architect, ProjectManager, Engineer, QAEngineer
    AGENT_CLASSES = [("Router", Router), ("HistoryAgent", HistoryAgent),
                     ("MathAgent", MathAgent), ("Researcher", Researcher), ("Writer", Writer),
                     ("ProductManager", ProductManager), ("Architect", Architect),
                     ("ProjectManager", ProjectManager), ("Engineer", Engineer),
                     ("QAEngineer", QAEngineer)]
    ENTRY = "Router"
    SERVICES = [("qa", "Router"), ("rg", "Researcher"), ("cg", "ProductManager")]
else:
    from agents_qa import Router, HistoryAgent, MathAgent
    AGENT_CLASSES = [("Router", Router), ("HistoryAgent", HistoryAgent),
                     ("MathAgent", MathAgent)]
    ENTRY = "Router"
    SERVICES = [("answer_question", "Router")]

_NAMES = [n for n, _ in AGENT_CLASSES]
_bl.PRIORITY_TABLE = _build_prio(_NAMES, PRIO)
_bl.PREDICT_TIME_TABLE = _build_pred(_NAMES)

if __name__ == "__main__":
    multiprocessing.set_start_method("spawn")

    # 可用 GPU 由环境变量指定（共享集群上经常只有部分卡空闲）：
    #   CERES_DEVICES=0,1 -> 2 个实例；不设则用 0,1,2,3
    _devs = [int(x) for x in os.environ.get("CERES_DEVICES", "0,1,2,3").split(",") if x != ""]
    _inst = len(_devs)

    workflow = Workflow()
    workflow.add_engine(engine_type="vllm", model=MODEL, dtype="float16",
                        max_num_seqs=MAX_SEQS, enable_chunked_prefill="",
                        tensor_parallel_size=1, gpu_memory_utilization=GPU_UTIL,
                        instances=_inst, serving_type="normal")
    for name, cls in AGENT_CLASSES:
        workflow.add_agent_llm(agent_name=name, agent_class=cls, use_model=MODEL)
    for svc, entry in SERVICES:
        workflow.add_service(service=svc, entry_agent_name=entry,
                             request_keys=["question"])
    print(f"[launcher] app={APP} services={SERVICES}", flush=True)

    controller = ControllerV2(node_name="127.0.0.1", workflow=workflow,
                              init_device_map={MODEL: {"normal": [[d] for d in _devs]}})
    print(f"[launcher] devices={_devs} instances={_inst}", flush=True)
    controller.launch_all()