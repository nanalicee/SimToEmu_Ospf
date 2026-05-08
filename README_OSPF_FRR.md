# OSPF：Batfish 与 FRR 控制面融合说明

本文描述**当前主用**的闭环流程：Batfish 侧建模 **Area 1（node4–6）**，FRR（Docker **r1–r3**）侧运行 **Area 0**；通过脚本在 FRR 上**动态注入** Batfish 推导的 Area 1 前缀，再将 FRR Area 0 的域内路由以**脚本模拟 Type 3 LSA**的方式**回灌**到 Batfish。

文末保留对旧方案 `apply_batfish_to_frr.py`（静态路由 + redistribute）的简短索引，二者**不要混用**在同一实验结论中。

---

## 0. 仓库目录（SimToEmu）

本实验以 **`SimToEmu/`** 为仓库根：其中包含 `scripts/`、`conf/`、`results/`、`docker-compose.yml`、`README_OSPF_FRR.md` 等。所有脚本将 **`ROOT`** 自动设为 **`SimToEmu`**（即 `scripts/` 的上一级目录）。

**Git：** 在 **`SimToEmu`** 下执行 `git init`（或把工作区根切换为该目录），不要使用整个 `$HOME` 作为仓库根。

### 0.1 建议纳入 Git 的路径（便于之后在远端仓库更新）

以下内容由 **`.gitignore` 放行**（可被正常 `git add`），中间产物如 `results/`、各类 `*.log`、运行时回灌 **`external_ospf_inter_area_routes.jsonl`** 等已被忽略：

| 类别 | 路径 |
|------|------|
| 说明文档 | **`README_OSPF_FRR.md`** |
| 主流程与其它脚本 | **`scripts/batfish_inject_and_export.sh`**、`scripts/prepare_and_start_frr.sh` |
| Python 助手 | **`scripts/frr_export_to_batfish_jsonl.py`**、`scripts/scapy_icmp_responder.py`、`scripts/manage_scapy_stub_responders.sh`、`scripts/manage_frr.sh` |
| 脚本目录元数据（可选） | `scripts/.gitignore` |
| 编排 | **`docker-compose.yml`** |
| 拓扑与快照配置 | **`conf/`**（按需在首次提交中包含；其他实验拓扑可一并跟踪） |
| 旧链路（可选） | `apply_batfish_to_frr.py`、`export_to_emulator.py` |

在 **`SimToEmu/`** 下首次提交并联到远端时可参考：

```bash
cd SimToEmu
git add README_OSPF_FRR.md docker-compose.yml \
  scripts/batfish_inject_and_export.sh scripts/prepare_and_start_frr.sh \
  scripts/frr_export_to_batfish_jsonl.py scripts/manage_scapy_stub_responders.sh \
  scripts/manage_frr.sh scripts/scapy_icmp_responder.py scripts/.gitignore \
  apply_batfish_to_frr.py export_to_emulator.py \
  conf/
git status    # 确认无 results/、*.log、external_ospf*.jsonl
git commit -m "SimToEmu: Batfish–FRR fusion scripts and documentation"
git remote add origin <你的仓库 URL>    # 仅首次
git branch -M main                      # 若你希望主分支名为 main
git push -u origin main
```

若你希望**先只推文档与脚本、以后再补 `conf/`**，可从上面的 `git add` 中去掉 `conf/` 或改为只添加所需子目录。

---


## 1. Batfish 使用的拓扑目录与 Snapshot / Network 语义

### 1.1 快照目录（Topology / Snapshot on disk）

Batfish **只加载**快照根目录下的配置文件，本仓库主实验使用：

| 项目 | 路径（相对仓库根 **SimToEmu**；脚本自动将 `ROOT` 设为 `SimToEmu` 目录） |
|------|----------------------------------------------------------|
| **快照根目录** | `conf/fattree2-ospf-bfstrict/` |
| 路由器配置 | `conf/fattree2-ospf-bfstrict/configs/`（如 `node4.cfg`–`node6.cfg` 等） |
| **外部 OSPF 域间路由注入文件** | `conf/fattree2-ospf-bfstrict/external_ospf_inter_area_routes.jsonl` |

脚本中由环境变量 **`BF_SNAPSHOT_DIR`** 指向上述快照根目录；未设置时默认为  
`$ROOT/conf/fattree2-ospf-bfstrict`。

### 1.2 PyBatfish 中的 Network 与 Snapshot 名称

Batfish 服务端将数据放在 **network（容器名）** + **snapshot（快照名）** 下。主脚本通过 PyBatfish 调用：

| 参数 | 环境变量 | 默认值 | 含义 |
|------|----------|--------|------|
| 网络名 | `BF_NETWORK_NAME` | `ospf-test` | `Session.set_network(...)`，避免与失败任务残留冲突时可每次改为新名 |
| 快照名 | `SNAPSHOT_NAME` | `ospf-snapshot` | `init_snapshot(conf_dir, name=..., overwrite=True)` 中的逻辑名 |

同一 `BF_SNAPSHOT_DIR` 物理目录可多次 `overwrite=True` 上传；**是否带回灌**取决于该目录下 **`external_ospf_inter_area_routes.jsonl` 在本次 `init_snapshot` 之前是否为空或非空**。

### 1.3 FRR 侧配置目录（与 Batfish 分离）

FRR 三台容器使用的**独立**配置 tree 为：

| 项目 | 路径 |
|------|------|
| FRR 拓扑与 `node_*.conf` | `conf/fattree2-ospf/`（由 `prepare_and_start_frr.sh` 生成） |
| 挂载到容器的配置 | `conf/fattree2-ospf/configs/node_1.conf`–`node_3.conf` |

Batfish **不解析**这组 FRR 配置文件；它只消费 `fattree2-ospf-bfstrict` 中的厂商风格配置（如 Cisco）。

---

## 2. 整体设计：两侧“注入”各自解决什么

| 方向 | 目的 | 实现形式 |
|------|------|----------|
| **Batfish → FRR** | 把 Batfish 里 Area 1 的 OSPF 可达前缀，弄到 FRR **r1（ABR 角色）** 上，使 r2/r3 在 Area 0 内看到这些前缀的**域间（N IA）**语义 | Linux **veth + netns** stub 接口 + FRR **`network <p> area 1`** 运行时注入（不写回 `node_1.conf`） |
| **FRR → Batfish** | Batfish 不支持真实 OSPF LSA 收发；用文件把 FRR Area 0 **域内**前缀包装成**域间路由**，在 **node4（ABR）** 上等价于从 Area 0 收到摘要 | 快照内 **`external_ospf_inter_area_routes.jsonl`**（JSON Lines），在 **iBDP dataplane 计算的 OSPF 初始化阶段**并入 `OspfRoutingProcess` |

---

## 3. 端到端流程与脚本

### 3.1 前置条件

1. **Batfish** 服务监听 **`127.0.0.1:9996`**（或你设置的 `BF_HOST`/`BF_PORT`），例如本仓库 Bazel 编译的 `allinone_main`。未启动时，`batfish_inject_and_export.sh` 在阶段 1 会连接失败。
2. **Docker**：存在并可运行容器 **r1、r2、r3**。
3. **权限**：主脚本需 **`sudo`**（`docker`、`nsenter`、`ip netns`）。

### 3.2 第一步：拉起 FRR Area 0

**脚本：** `scripts/prepare_and_start_frr.sh`

**执行方式示例：**

```bash
sudo bash scripts/prepare_and_start_frr.sh
```

**作用概要：**

- 写入/刷新 `conf/fattree2-ospf/topology.json` 与 `configs/node_1.conf`–`node_3.conf`；
- 重建并启动容器 r1–r3，`--network none` + 主机侧 veth 接入容器接口；
- 在互联接口上配置 **`ip ospf network point-to-point`**，便于 OSPF 尽快到 **Full**；
- 启动 ospfd/zebra。

**阶段效果：** r1–r3 在 **10.0.1.0/24、10.0.2.0/24、10.0.3.0/24** 上形成 Area 0 域内收敛；**此时尚未**执行本仓库的 Area 1 stub 注入。

### 3.3 第二步：Batfish 查询 + FRR 注入 + FRR 导出 + Batfish 回灌

**脚本：** `scripts/batfish_inject_and_export.sh`

**执行方式示例：**

```bash
cd /path/to/SimToEmu
sudo env \
  BF_SNAPSHOT_DIR="$PWD/conf/fattree2-ospf-bfstrict" \
  BF_NETWORK_NAME="ospf-loop-$(date +%s)" \
  SNAPSHOT_NAME="ospf-loop" \
  bash scripts/batfish_inject_and_export.sh
```

（未设置 `BF_SNAPSHOT_DIR` 时，脚本默认使用 `$ROOT/conf/fattree2-ospf-bfstrict`，`ROOT` 为 **SimToEmu** 根目录。）

**分阶段步骤与产出：**

| 阶段 | 行为 | 主要产出文件（默认在 `results/`，或因权限落到 `/tmp/bf_results_*`） |
|------|------|----------------------------------------------------------------------|
| **0** | 对 **r1、r2、r3** 执行 `vtysh -c "show ip route"`，写入一个文件（**尚未**在本次运行内向 r1 注入 Area 1 网络） | `frr_route_baseline.txt` |
| **1** | 若 `external_ospf_inter_area_routes.jsonl` 非空则备份为 `.bak`，再**清空**该文件 → PyBatfish `set_network`、`init_snapshot(BF_SNAPSHOT_DIR, overwrite=True)` → **`routes()`** 全表筛选 **node4、5、6** → **`area1_networks_baseline.csv`**（Batfish **未回灌**状态）；同时解析 Batfish 路由与快照 `configs/node*.cfg` 中 **`network … area 1`**，生成待注入前缀列表 **`area1_networks.txt`**，并写 **`node4_routes_batfish.csv`** / **`node4_routes_batfish.txt`** | `area1_networks_baseline.csv`、`area1_networks.txt`、等 |
| **2–4** | 清理 r1 上历史 **bfv\***、`bfnetns*`、旧 **`network … area 1`**；按 `area1_networks.txt` 逐条创建 **veth + netns**，在 **r1** 上 **`network <prefix> area 1`** | **`bf_injected_mapping.tsv`**（prefix、r1 接口与 IP、netns、对端 IP） |
| **5** | 再次对 **r1–r3** `show ip route` | **`frr_route_exp.txt`** |
| **6** | 默认 **`FRR_EXPORT_MODE=area0-to-batfish`**：三台 `show ip ospf route`，解析 **Area 0 域内 `N` 路由**，过滤前缀 **`10.0.*`** → **`frr_inter_area_prefixes.txt`**（典型为 **10.0.1/2/3.0/24**） | `frr_inter_area_prefixes.txt` |
| **7** | 调用 **`frr_export_to_batfish_jsonl.py`** 生成 **`external_ospf_inter_area_routes.jsonl`**；第二次 **`init_snapshot`** + **`routes()`**，导出 node4–6 → **`area1_networks_exp.csv`** | **`conf/fattree2-ospf-bfstrict/external_ospf_inter_area_routes.jsonl`**、`area1_networks_exp.csv` |

**脚本日志：** `scripts/batfish_inject_and_export.log`

### 3.4 可选：Stub 侧 ICMP（数据面连通性）

**脚本：** `scripts/manage_scapy_stub_responders.sh`

在 **`bf_injected_mapping.tsv`** 就绪后：

```bash
bash scripts/manage_scapy_stub_responders.sh results/bf_injected_mapping.tsv start
```

在各 **bfns*** netns 中运行 Scapy ICMP 应答，便于从 FRR 侧 ping stub 前缀。

---

## 4. 向 FRR 注入路由的形式、格式、内容与过程

### 4.1 形式（如何进入 FRR）

- **不改变**挂载的 **`node_1.conf`**：注入在**运行时**通过 **`vtysh`** 下发。
- **数据面：** 对每个待注入前缀，在 **r1 的 network namespace**（Docker 进程的 PID namespace）内创建 **`bfvN`**，在主机/netns **`bfNsN`** 内创建对端，使该前缀在 r1 上成为 **直连 + OSPF 启用的链路**。
- **控制面：** 在 **`router ospf`** 上下文中执行：**`network <prefix> area 1`**，使上述前缀作为 **Area 1** 在 r1 上宣告；r2/r3 仅从 Area 0 侧收到时表现为 **区域间路由（N IA）**（与传统 ABR 发 Type 3 的拓扑效果类似，但并非真实 LSA 报文）。

### 4.2 注入前缀列表从哪里来（内容）

- 来源：**Batfish** 对该快照 **`routes()`** 的结果，筛选节点 **node4–6**，且 **`Protocol`（或等价列）精确为 `ospf`**，且前缀在快照 **`configs/*.cfg`** 中声明为 **`network … area 1`** 的汇总网段。
- **典型内容：** 与本实验拓扑一致时为 **`10.1.45.0/24`、`10.1.56.0/24`、`10.1.64.0/24`** 三条（不包含 `/32` 主机路由行）。

写入文件：**`results/area1_networks.txt`**（每行一个 **`A.B.C.D/len`**）。

### 4.3 veth / IP 分配（格式约定）

对每个前缀 **`P/L`**：

- 取该网段内**前两个可用主机地址**（脚本内 `calc_ips`）：依次为 **r1 接口 `bfvN` 地址**、**stub netns 侧地址**，掩码长度为 **`L`**。
- **映射表 TSV：** 首行为表头：`prefix`, `r1_if`, `r1_ip`, `ns_name`, `ns_if`, `ns_ip`。  
文件：**`results/bf_injected_mapping.tsv`**。

### 4.4 过程小结（FRR）

1. 读 **`area1_networks.txt`**。  
2. 清理旧的 **bfv\*/bfp\*/bfns\*** 与 r1 上旧的 **`network * area 1`**。  
3. 对每个前缀：建链、赋址、 **`network <prefix> area 1`**。  
4. 等待 OSPF 更新后导出路由表对比（baseline vs exp）。

---

## 5. 向 Batfish 回灌（注入）路由的形式、格式、内容与过程

Batfish **不运行**对等体之间的 OSPF 报文交换；跨“仿真 / 真实”边界的 **`Type 3 LSA`** 语义由快照根目录下的 **JSON Lines 文件** 在 ** dataplane 插件**入口读入并完成。

### 5.1 文件路径与编码形式

| 项目 | 说明 |
|------|------|
| **路径** | **`<BF_SNAPSHOT_DIR>/external_ospf_inter_area_routes.jsonl`** |
| **编码** | **UTF-8**，**JSON Lines**：每行一个 JSON 对象（可含 `#` 注释行跳过由解析器忽略——见下文 Java 解析器） |

该相对路径常量名在 Batfish 代码中为 **`BfConsts.RELPATH_EXTERNAL_OSPF_INTER_AREA_ROUTES`**（值为 `external_ospf_inter_area_routes.jsonl`）。

### 5.2 每行 JSON 的字段含义（格式与内容）

与类 **`ExternalOspfInterAreaRoute`**（包 `org.batfish.dataplane.ibdp`）一致：

| JSON 字段 | 类型 | 必填 | 含义 |
|-----------|------|------|------|
| **`prefix`** | 字符串，`A.B.C.D/len` | 是 | 作为 **OSPF Inter-Area（Type 3 语义）** 的目的前缀 |
| **`targetNode`** | 字符串 | 是 | 接收该注入的 Batfish **主机名**，与配置中 **`hostname`** 一致（如 **`node4`**） |
| **`targetVrf`** | 字符串 | 是 | 通常为 **`default`** |
| **`area`** | 整数 | 是 | 该路由在接收路由器上归入的 **OSPF 区域编号**（当前方案为 **`0`**：表示「从 Area 0 侧学到的摘要」语义，由脚本配合 ABR **`node4`** 再往 Area 1 传播） |
| **`metric`** | 整数 | 是 | 注入的 **开销**（常见 **`30`**，随后经 dataplane **incrementalCost** 等在跨链路传播时累加） |
| **`nextHopIp`** | 字符串，IPv4 | 是 | 必须落在 **`targetNode` 上、`area` 对应且 OSPF 使能**的某接口子网内；脚本由 **`BF_REINJECT_HANDOFF_NETWORK`**（默认 **`10.0.4.0/24`**）选出 **本网第一个主机地址**（常为 **`10.0.4.1`**），与 **`node4` 的 GigabitEthernet0/2（Area 0）** 一致 |
| **`tag`** | 整数 | 可省略 | 默认 **0** |

**示例（Area 0 域内三块网段→回灌为三行）：**

```json
{"prefix": "10.0.1.0/24", "targetNode": "node4", "targetVrf": "default", "area": 0, "metric": 30, "nextHopIp": "10.0.4.1", "tag": 0}
{"prefix": "10.0.2.0/24", "targetNode": "node4", "targetVrf": "default", "area": 0, "metric": 30, "nextHopIp": "10.0.4.1", "tag": 0}
{"prefix": "10.0.3.0/24", "targetNode": "node4", "targetVrf": "default", "area": 0, "metric": 30, "nextHopIp": "10.0.4.1", "tag": 0}
```

**跳过规则（由 `frr_export_to_batfish_jsonl.py` 写入前过滤）：**

- 若 **`prefix`** 恰为 **`targetNode` 在该 `area` 下的直连 OSPF 网段**，则**不写入**（避免与直连/域内冲突）。

### 5.3 生成工具与环境变量

**脚本：** `scripts/frr_export_to_batfish_jsonl.py`

**调用（由 `batfish_inject_and_export.sh` 封装）：**

```bash
BF_REINJECT_SOURCE_AREA=0 \
BF_REINJECT_HANDOFF_NETWORK=10.0.4.0/24 \
python3 scripts/frr_export_to_batfish_jsonl.py \
  results/frr_inter_area_prefixes.txt \
  conf/fattree2-ospf-bfstrict/configs \
  conf/fattree2-ospf-bfstrict/external_ospf_inter_area_routes.jsonl
```

可选环境变量：

| 变量 | 默认 | 含义 |
|------|------|------|
| `BF_REINJECT_SOURCE_AREA` | `0` | 选取 **targetNode** 上属于该 area 的 OSPF 接口，用于 **`nextHopIp`/`area` 一致性校验** |
| `BF_REINJECT_TARGET_NODE` | `node4` | 回灌目标主机名 |
| `BF_REINJECT_TARGET_VRF` | `default` | VRF |
| `BF_REINJECT_METRIC` | `30` | 注入 metric |
| `BF_REINJECT_HANDOFF_NETWORK` | （无） | 指定 handoff；不设则按 area 中网段字典序取第一个 |

### 5.4 Batfish 内核中的读入时机与收敛行为（过程）

1. **`IncrementalDataPlanePlugin.computeDataPlane(snapshot)`** 加载 **`external_ospf_inter_area_routes.jsonl`**（若不存在或为空则无注入）。  
2. **`IncrementalBdpEngine`** 按 **`targetNode`** 将记录列表挂到对应 **`VirtualRouter`**。  
3. **`OspfRoutingProcess`** 在 **`initializeIntraAreaRoutes()` → `initializeExternalInterAreaRoutes()`** 中：仅当路由器为 **ABR**（且 VRF、`area` 合法）时，校验 **`nextHopIp`** 落在 **同 `area` 的某 OSPF 使能接口前缀**内，再构造 **`OspfInterAreaRoute`** 合并进 **`_interAreaRib`**，并进入后续与正常 OSPF **域间通告**一致的迭代（含 **`getIncrementalCost`** 等对跨链路度量的叠加）。  

因此：**回灌路由参与 Incremental BDP（iBDP）数据面计算中 OSPF 进程的 IGP 阶段**，而非简单写入最终主 RIB 后固定不变。

**“未回灌”基线：** 主脚本在**第一次** `init_snapshot` 前将 **`external_ospf_inter_area_routes.jsonl` 截断为空**，此时 Batfish **仅依据配置文件**收敛；**回灌后**第二次 `init_snapshot` 会重新读取**已写入的 JSONL**并再收敛。

---

## 6. 主要产物一览

| 文件 | 含义 |
|------|------|
| `results/frr_route_baseline.txt` | FRR r1–r3 **注入 Area 1 之前**的全路由表 |
| `results/frr_route_exp.txt` | **注入 Area 1 之后**的全路由表 |
| `results/area1_networks_baseline.csv` | Batfish **node4–6**，**清空 JSONL 后**一次收敛的 **`routes()`** 全表 |
| `results/area1_networks_exp.csv` | **写入 JSONL 后**再收敛的同范围路由表 |
| `results/frr_inter_area_prefixes.txt` | 默认模式下从 FRR 汇出的 **Area 0** 前缀列表（供生成 JSONL） |
| `conf/fattree2-ospf-bfstrict/external_ospf_inter_area_routes.jsonl` | 回灌条目（JSON Lines） |
| `results/bf_injected_mapping.tsv` | Batfish→FRR 每条注入前缀与 veth/netns IP 映射 |

---

## 7. Legacy：静态路由导出（`apply_batfish_to_frr.py`）

旧流程通过 Batfish 查询 OSPF 路由，生成 **`ip route` + redistribute static`** 写入 **`conf/fattree2-ospf/configs/node_*.conf`**，与本篇 **veth + `network area 1` + JSONL 回灌** 方案**并行存在**时容易混淆。**新实验请以本文第 3 节脚本为准**。

若仍需旧流程，可参考原脚本参数（`--snapshot-dir ./conf/fattree2-ospf`、`--host`、`--port` 等）。

---

## 8. `FRR_EXPORT_MODE` 说明

| 取值 | 行为 |
|------|------|
| **`area0-to-batfish`**（默认） | 从 **`show ip ospf route`** 抽取 **Area 0 域内 `N`** 行，写入 **`frr_inter_area_prefixes.txt`**，再通过 **`frr_export_to_batfish_jsonl.py`** 生成等价 **Type 3** 语义回灌。**推荐**与你的“FRR Area 0 → Batfish IA”模型一致 |
| **`legacy`** 或其它 | 仅从 r2/r3 收集 **`N IA`**，并与 **`area1_networks.txt`** 求交；用于更早的实验形态 |
