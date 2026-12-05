# PREBLE_STUB: server.py 只用 GPUConfig 作为"如何启动一个 runtime"的配置容器：
#   GPUConfig(gpu_id=device, url=None, use_ssh=False, runtime_args=server_args)
# 我们通过 runtime_urls 自带引擎（不用它的模型加载路径），所以只需一个
# 承载这四个字段的普通对象。
class GPUConfig:
    def __init__(self, gpu_id=None, url=None, use_ssh=False, runtime_args=None):
        self.gpu_id = gpu_id
        self.url = url
        self.use_ssh = use_ssh
        self.runtime_args = runtime_args or {}

    def __repr__(self):
        return f"GPUConfig(gpu_id={self.gpu_id}, url={self.url}, use_ssh={self.use_ssh})"
