# 2026-11-27 RoCE 闪断后 GID index 漂移与 roce-gid-guard 修复

时间均为 Asia/Shanghai。node1 = `csco-k8s-01`（Prefill，`ens65np0`，172.31.230.111），node2 = `csco-k8s-02`（Decode，`ens65np1`，172.31.230.112），RDMA 设备均为 `mlx5_0` port 1。

## 现象

- 10:23 起经 Qwen 的请求全部失败（下游 Splunk AO 验收中的 ChatBot 报 `[LLM error] RuntimeError`）。DGD 一直显示 Ready，Dynamo `/live`、`/health` 正常。
- 旧 Decode 日志中 KV 传输累计 217 次失败，错误为 `NIXL_ERR_REMOTE_DISCONNECT` / `NIXL_ERR_NOT_FOUND`。
- 17:51 删除旧 Decode Pod 后，新 Decode 进程启动即退出（`NIXL_ERR_BACKEND`），进入 `CrashLoopBackOff`；UCX 报 `invalid gid[3] on mlx5_0:1`。

## 证据

内核日志，两台节点同一秒断开，约 38 秒后恢复（两端同时闪断，更可能是交换机侧事件；当天各只有这一次）：

```text
2026-11-27T10:23:28+08:00 CSCO-K8S-01 kernel: mlx5_core 0000:03:01.0 ens65np0: Link down
2026-11-27T10:24:05+08:00 CSCO-K8S-01 kernel: mlx5_core 0000:03:01.0 ens65np0: Link down
2026-11-27T10:24:06+08:00 CSCO-K8S-01 kernel: mlx5_core 0000:03:01.0 ens65np0: Link up
2026-11-27T10:23:28+08:00 CSCO-K8S-02 kernel: mlx5_core 0000:03:01.0 ens65np1: Link down
2026-11-27T10:24:06+08:00 CSCO-K8S-02 kernel: mlx5_core 0000:03:01.0 ens65np1: Link down
2026-11-27T10:24:06+08:00 CSCO-K8S-02 kernel: mlx5_core 0000:03:01.0 ens65np1: Link up
```

闪断后的 GID 表（`/sys/class/infiniband/mlx5_0/ports/1/`，省略全零条目），index 3 空缺：

```text
node1                                                   node2
0 fe80::a288:c2ff:fe34:e8e6  IB/RoCE v1  ens65np0        0 fe80::a288:c2ff:fe34:e8e7  IB/RoCE v1  ens65np1
1 fe80::a288:c2ff:fe34:e8e6  RoCE v2     ens65np0        1 fe80::a288:c2ff:fe34:e8e7  RoCE v2     ens65np1
2 ::ffff:172.31.230.111      IB/RoCE v1  ens65np0        2 ::ffff:172.31.230.112      IB/RoCE v1  ens65np1
4 ::ffff:172.31.230.111      RoCE v2     ens65np0        4 ::ffff:172.31.230.112      RoCE v2     ens65np1
```

2026-07-23 基线中 RoCE v2 IPv4 位于 index 3（[roce-baseline.md](roce-baseline.md)），DGD 因此写死 `UCX_IB_GID_INDEX=3`。在运行中的 Prefill 容器内用 `ucx_info -d` 对比：`UCX_IB_GID_INDEX=3` 时 `mlx5_0:1` 没有 `rc_mlx5`/`dc_mlx5` transport；`4` 或 `auto` 时两者都可用（`auto` 选中 4）。

## 根因

链路断开时内核删除 IPv4 GID，恢复后重新加入。Prefill/Decode 进程的 QP/地址句柄仍引用旧的 RoCE v2 条目（index 3），被引用的槽位在引用释放前不能复用，所以重新加入的 RoCE v2 IPv4 条目只能写入下一个空槽 index 4；未被引用的 RoCE v1 条目仍回到 index 2。

- 运行中的进程：旧条目已失效，KV 传输全部失败；Dynamo 健康检查不覆盖 RDMA，所以没有自动重启。
- 新进程：写死的 index 3 已为空，UCX 没有 RDMA transport，NIXL 初始化失败。

只要闪断时 worker 在运行，这种错位就会再次出现，所以 GID index 不能写死，运行中的 worker 也必须能发现 GID 失效。

## 修复

新增 [`pd-disaggregation/dynamo/roce-gid-guard.yaml`](../dynamo/roce-gid-guard.yaml)，同时修改 Phase 2 DGD（当前生效）与 Phase 1 回滚基线 DGD：

- 两个 worker 以 `roce-gid-guard run python3 -m dynamo.vllm ...` 启动：解析 `mlx5_0:1` 当前 index 最小的 RoCE v2 IPv4 GID，导出 `UCX_IB_GID_INDEX` 后 `exec` vLLM；链路未恢复时最长等待 600 秒。
- liveness 改为 `roce-gid-guard live`：启动时记录的 GID 条目连续 20 秒不存在或改变即失败，kubelet 重启容器并重新解析；否则照旧检查 `/live`。周期 5 秒、阈值 1 不变。
- DGD 中 `UCX_IB_GID_INDEX` 改为 `auto`，只供 `kubectl exec` 诊断使用。
- `validate-roce.sh` 增加 `roce-gid-guard status`，不是 `RESULT: OK` 时退出非 0；`rollback-phase2.sh` 先应用守护 ConfigMap，并校验回滚基线经守护启动。

上线前在运行中的 Prefill 容器（dash）内对脚本执行 18 项测试，全部通过：真实 sysfs 解析为 4、错位在 20 秒宽限期内只告警、超过宽限期失败、恢复后清除标记、按数字而非字典序扫描（index 10 与 2）、优先最小 index、链路断开时等待及超时、链路恢复后继续启动、HTTP `/live` 失败、参数透传（含 JSON 引号）。单次 `live` 约 17 ms。

## 上线与验证

| 时间 | 事件 |
|---|---|
| 18:06 | 备份 live DGD；`kubectl diff` 确认 live 与仓库 Phase 2 清单无漂移 |
| 18:15:20 | `kubectl apply` ConfigMap 与 DGD；operator 重建 Prefill、Decode |
| 18:15:3x | 启动日志：node1 `GID index 4 (172.31.230.111); UCX_IB_GID_INDEX auto -> 4`，node2 `GID index 4 (172.31.230.112)` |
| 18:18:03 | 两个 worker 1/1 Ready，DGD `successful` |
| 18:18 | 经 NodePort 发送 3 次中文 chat completion，均为 HTTP 200（6.8 s / 3.1 s / 3.1 s）；Decode 日志 `KV Transfer metrics: Num successful transfers=1, Avg xfer time (ms)=82.127`；两端 `roce-gid-guard status` 为 `RESULT: OK`；日志中无 `NIXL_ERR` 或 `invalid gid` |

服务中断时段为 10:23:28 至 18:18（约 7 小时 55 分）。

## 遗留事项

- 两端同时闪断的原因尚未查明，需要查看 Nexus 对应端口与系统日志。
- 目前没有 KV 传输失败率告警；Dynamo 健康检查仍不覆盖 RDMA 数据面，守护只覆盖 GID 失效这一种情况。
