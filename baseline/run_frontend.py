
import os as _os
_BASE = _os.environ.get("CERES_ROOT") or _os.path.dirname(_os.path.abspath(__file__))
# -*- coding: utf-8 -*-
"""Ceres frontend: replay a trace, and also record the final answer text.

CERES_APP=qa|rg|cg selects entry agent + dataset.
CERES_SERVICE / CERES_MARK are used by the co-location experiments.
CERES_RECORD_RESULT=1 (default) adds the final payload to msg_data so the run can be scored
afterwards -- upstream only stores timings, which makes accuracy comparison impossible.
"""
import datetime
import json
import os
import time

from framework.frontend import Frontend, AgentscopeDataset
from framework.frontend.frontend import Frontend as _F
from framework.message import KafkaMessageHandler
from framework.workflow import Workflow

APP = os.environ.get("CERES_APP", "qa")
TRACE = os.environ.get("CERES_TRACE", f"{_BASE}/trace_5.csv")
SERVICE = os.environ.get("CERES_SERVICE", "answer_question")
MARK = os.environ.get("CERES_MARK", "")
RECORD = os.environ.get("CERES_RECORD_RESULT", "1") == "1"
EX = f"{_BASE}/fe_root/examples/AgentScope"


def _process_messages(self):
    """与上游同构，额外把 origin_data 存下来（用于事后判分）。"""
    print("start processing...")
    records = []
    path = f"data/msg_data_{self.lab_mark}.json"
    if os.path.exists(path):
        with open(path) as fh:
            records = json.load(fh)

    t1 = time.time()
    while not self.stop_event.is_set():
        if not self.message_queue.empty():
            msg = self.message_queue.get()
            action_timing = msg.get_action_timing()
            for action in action_timing:
                if isinstance(action.get("timestamp"), datetime.datetime):
                    action["timestamp"] = action["timestamp"].strftime("%Y-%m-%d %H:%M:%S.%f")[:-3]
            record = {
                "msg_id": msg.get_id(),
                "service": msg.get_service_name(),
                "action_timing": action_timing,
                "duration": msg.get_duration_seconds(),
                "timestamp": datetime.datetime.now().strftime("%Y-%m-%d %H:%M:%S.%f")[:-3],
            }
            if RECORD:
                try:
                    record["result"] = msg.get_origin_data()
                except Exception:
                    record["result"] = None
            records.append(record)
            print(f"Processed and saved msg_id={msg.get_id()} at {record['timestamp']}", flush=True)

        if time.time() - t1 > 5:
            with open(path, "w") as fh:
                json.dump(records, fh, indent=4)
            print("[write msg]", flush=True)
            t1 = time.time()


_F.process_messages = _process_messages

if APP == "rg":
    from datasets_extra import JsonlDataset
    ENTRY = "Researcher"
    dataset = JsonlDataset(os.path.join(EX, "truthfulqa.jsonl"), key="question")
elif APP == "cg":
    from datasets_extra import JsonlDataset
    ENTRY = "ProductManager"
    dataset = JsonlDataset(os.path.join(EX, "humaneval.jsonl"), key="question")
else:
    ENTRY = "Router"
    dataset = AgentscopeDataset("gsm8k", "mmlu")

if __name__ == "__main__":
    print(f"[frontend] app={APP} entry={ENTRY} service={SERVICE} mark={MARK} "
          f"record_result={RECORD} trace={TRACE}", flush=True)
    handler = KafkaMessageHandler()
    handler.initialize(bootstrap_servers="127.0.0.1:9092", consumer_target_name="Frontend")

    workflow = Workflow()
    workflow.add_service(service=SERVICE, entry_agent_name=ENTRY,
                         request_keys=["question"])

    frontend = Frontend(message_handler=handler, workflow=workflow, dataset=dataset)
    frontend.lab_mark = MARK
    frontend.start_generate(trace_csv_file_path=TRACE, sample_interval=1, scale_factor=1)
