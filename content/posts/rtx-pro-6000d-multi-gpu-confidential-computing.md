---
title: "RTX PRO 6000D 多卡推理机密计算受限分析与架构规避方案"
date: 2026-12-04T02:10:00+08:00
draft: false
toc: true
tags: ["机密计算", "TEE", "GPU", "NVIDIA", "RTX PRO 6000D", "大模型推理", "架构"]
categories: ["技术/架构"]
summary: "深入拆解 PCIe 散卡（RTX PRO 6000D）多卡推理在 BAR1/ACS/IOMMU 与 NVIDIA 官方 GPU CC 下的物理与原厂死结，结合火山引擎 Jeddak AICC 架构与报价反推验证边界，并给出双进程解耦（CPU TEE 网关 + 裸金属算力洁净室）的工程规避方案与商业分层建议。"
---

## 一、 终极参照系：满血性能与满血安全的两个极端

在讨论 RTX PRO 6000D 的规避方案前，必须先锚定行业内唯二能跑出 **8 卡 TP=8 满血推理性能** 的标准基线：**非 TEE 裸金属方案** 与 **全链路 TEE 整机方案（HGX PPCIe / 多卡 CC）**。

### 1.1 非 TEE 满血方案：裸金属 8 卡 PCIe P2P

![基线 A：非 TEE 满血方案（裸金属 8 卡 PCIe P2P）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/01-baseline-a-non-tee-p2p.svg)

**强依赖清单**：

* **硬件**：任意支持 PCIe Switch（如 Broadcom PEX890xx）的 8 卡 PCIe 服务器 + RTX PRO 6000D 等散卡。
* **底层开关**：BIOS 开启 `Above 4G Decoding` & `Resizable BAR`（Full BAR1）+ Switch 关闭 `ACS` + 内核参数 `iommu=pt`。
* **代价**：总线与显存完全不设防，无任何硬件级机密性保护。

---

### 1.2 TEE 满血方案：HGX 8 卡整机直通（Hopper PPCIe / Blackwell 多卡 CC）

![基线 B：TEE 满血方案（HGX 8 卡整机直通 · PPCIe / 多卡 CC）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/02-baseline-b-nvidia-ppcie.svg)

**强依赖清单（整机平台级门槛，依据 NVIDIA 官方 [Supported Platforms](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/supported-platforms) 与 [白皮书 WP-12554-001](https://docs.nvidia.com/nvidia-secure-ai-with-blackwell-and-hopper-gpus-whitepaper.pdf)）**：

* **CPU 型号**：Intel 支持 TDX 的至强处理器（如 Emerald Rapids / Granite Rapids）或 AMD 支持 SEV-SNP 的 EPYC 处理器（Milan / Genoa / Turin）。
* **GPU 型号与拓扑**：仅限 **HGX H100 / H200（SXM5，采用 PPCIe 多卡模式）** 或 **HGX B200 / B300（原生 Multi-GPU CC 与 Inline NVLink 加密，不再使用 legacy PPCIe 模式）** 整机底板（通常将 8 GPU + 4 NVSwitch 整体直通给单个 CVM）。
* **网络通信**：机内卡间走 NVLink（依据 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)，Hopper PPCIe 内部 NVLink 为明文放行、Blackwell 多卡 CC 硬件加密）；CPU ↔ GPU 走 PCIe 密文通道；**机间跨节点不支持 GPUDirect RDMA**，需经 CVM CPU 内存走加密网络转发；南北向走端到端 RA-TLS。
* **软件栈**：需严格匹配官方 [Supported Platforms](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/supported-platforms) 校验过的 Host/Guest OS、CUDA/驱动与固件版本组合（如 Hopper PPCIe 需 R570+ / CUDA 12.8+ 及固件 1.7.0+，Blackwell 多卡 CC 需对应高版本驱动与固件）。

---

## 二、 底层技术拆解：为什么在 RTX PRO 6000D 上二者不可兼得？

### 2.1 核心名词速览

| 分类 | 核心概念 | 一句话业务含义 |
| --- | --- | --- |
| **性能与总线** | **BAR1 (Above 4G / ReBAR)** | 显存在 PCIe 总线上的地址窗口。全开才能让多张显卡直接定位并互访整块显存。 |
| **性能与总线** | **PCIe Switch & P2P** | 连接多卡的物理交换芯片与卡间直写机制（Direct Write），8 卡大模型高速并行的命脉。 |
| **性能与总线** | **IOMMU (`iommu=pt`) & ACS** | 总线交警与隔离墙。开 ACS 强制流量绕道 CPU 检查（掐断 P2P）；设 `iommu=pt` 放行宿主机 DMA 免翻译直通。 |
| **安全与 TEE** | **CPU TEE (TDX / CVM)** | CPU 硬件加密内存（TME-MT）包裹的机密虚拟机，宿主机 Root 无法窥探内部明文。 |
| **安全与 TEE** | **VFIO & SWIOTLB** | 将物理卡透传进虚拟机的机制；Bounce Buffer 路径下数据经共享内存（SWIOTLB）中转。 |
| **安全与 TEE** | **GPU TEE (GPU CC / CPR)** | GPU 硬件信任根、Copy Engine 加密引擎与片上显存访问控制防火墙（CPR），阻断宿主机越权读写。 |
| **安全与 TEE** | **RoT / GSP / SEC2 & SPDM** | GPU 片上硬件信任根与安全微控制器（负责安全启动、密钥管理、指令验签与释放清零），经 SPDM 建链并输出远程证明。 |
| **安全与 TEE** | **TEE-I/O (TDISP / IDE)** | Blackwell 引入的 PCIe 硬件在线加密与直访协议，可替代软件 Bounce Buffer 拷贝以降低跨总线开销。 |

---

### 2.2 硬件总线机制：BAR1 / ACS / IOMMU 的性能与安全冲突

数据包从 GPU A 写到 GPU B，必须依次通过三道 PCIe 物理关卡：**能不能看见（BAR1）→ 能不能抄近道（ACS）→ 过路口要不要安检（IOMMU）**。

![底层机制拆解：BAR1 / ACS / IOMMU 单变量流量控制](/images/rtx-pro-6000d-multi-gpu-confidential-computing/03-bar1-acs-iommu-mechanism.svg)

**三者的正交与耦合关系**：

1. **功能正交**：BAR1 管地址窗口（BIOS 层）、ACS 管 Switch 路由（硬件层）、IOMMU 管 CPU 入口翻译与隔离（内核层）。
2. **性能“串联与门”耦合**：满血 P2P = `Full BAR1` **AND** `ACS=Off` **AND** `iommu=pt`，缺一不可。
3. **安全“强绑定”耦合**：IOMMU 只能管到经过 CPU 的流量。要做虚拟化强隔离就必须开启 `ACS=On`，而 `ACS=On` 会直接掐断 PCIe P2P——这是 PCIe 散卡架构在安全与多卡性能之间天然冲突的物理根源。

---

### 2.3 NVIDIA 官方机密计算架构与威胁模型（WP-12554-001 & 官方文档）

在理解 PCIe 物理冲突后，再看 NVIDIA 官方是如何构建 GPU 机密计算的。依据白皮书 [《NVIDIA Secure AI with Blackwell and Hopper GPUs》（WP-12554-001）](https://docs.nvidia.com/nvidia-secure-ai-with-blackwell-and-hopper-gpus-whitepaper.pdf) 与官方文档 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)，其硬件体系可以拆解为**控制面证明、片内显存边界、PCIe 数据面演进**三大支柱，以及由此决定的**三种官方硬件拓扑可行域**：

#### 2.3.1 片上信任根与双独立远程证明（Hardware RoT / GSP / SEC2 / SPDM）

GPU 出厂固化硬件信任根（RoT），由片上 **GSP** 与 **SEC2** 安全核负责安全启动、固件度量、临时会话密钥管理及复位清零；驱动通过 **SPDM** 建链认证。依据 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)，**CPU 证明与 GPU 证明相互独立**——租户验证方必须同时核验 CPU TEE、每张 GPU 的固件度量/模式/证书吊销状态，以及 Guest 引导链，全部通过后才能释放密钥。

![2.3.1 双独立远程证明与硬件信任链（控制面）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/03a-nvidia-cc-attestation.svg)

#### 2.3.2 显存保护边界与硬件防火墙（CPR）

官方文档明确指出，**GPU 显存内部依靠硬件访问控制（CPR 与 BAR0/BAR1/BAR2 防火墙）保护明文数据，而非显存加密**；同时在 `CC-On` 模式下禁用 JTAG 与性能计数器，并假设**整卡独占分配给单个 CVM**（**不支持 MIG、MPS 与 GPUDirect RDMA**；侵入式封装物理探针与故障注入亦不在 GPU 威胁模型范围内）。所有外部 Host 越权读写与传统 PCIe P2P 直写都会在防火墙侧被硬件拦断，数据只能经加解密气闸（CE / IDE）进出片内明文显存。

![2.3.2 GPU 硅片内显存边界与硬件防火墙（CPR 剖面）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/03b-nvidia-cc-cpr-firewall.svg)

#### 2.3.3 PCIe 跨界传输的两代演进（Bounce Buffer vs. TEE-I/O）

* **Gen 1 · Bounce Buffer 路径（Hopper / 通用）**：CVM 驱动使用 **AES-GCM-256** 加密数据写入非加密共享内存（SWIOTLB），再由 GPU **Copy Engine（CE）** 线速解密（配合滚动计数器防重放）写入 CPR；这是 PCIe 往返高频拷贝与延迟损耗的底层原因。
* **Gen 2 · TEE-I/O 路径（Blackwell）**：搭配支持 **PCIe TDISP + IDE** 的新一代 CPU 与固件，实现链路层硬件在线加密（Inline Encryption）直访，彻底旁路 SWIOTLB 并消除软件 Bounce Buffer 拷贝开销。

![2.3.3 PCIe 跨界传输两代演进：Bounce Buffer vs. TEE-I/O](/images/rtx-pro-6000d-multi-gpu-confidential-computing/03c-nvidia-cc-pcie-evolution.svg)

#### 2.3.4 硬件拓扑可行域：单卡 SPT vs. HGX 整机多卡

把上述防火墙与总线约束落到物理板卡形态上，NVIDIA 官方仅给出**三种可行硬件拓扑**——散卡 PCIe 形态被锁死在单卡孤岛（SPT），多卡满血并行强依赖 HGX NVSwitch 整机底板：

![2.3.4 NVIDIA 官方机密计算三种硬件拓扑可行域（从单卡到整机）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/03d-nvidia-cc-hardware-topologies.svg)

**官方威胁与防护边界一览**（截取自 [NVIDIA Official Docs — Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)）：

![NVIDIA 官方威胁与防护矩阵（Trust and Threat Model）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/ref-nvidia-threat-model.png)

> **关键边界提示**：上表第二行与 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model) 明确指出，Hopper PPCIe 仅加密 CPU ↔ GPU 的 PCIe 流量，**NVLink 卡间流量为明文**，必须依赖整机锁定与 NVSwitch 物理边界评估；仅 **Blackwell Multi-GPU CC** 在 NVLink 上提供原生硬件加密。

---

### 2.4 官方支持矩阵与 RTX PRO 6000D 的三道死关

落回到 RTX PRO 6000D 8 卡 PCIe 服务器，NVIDIA 官方 [Supported Platforms](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/supported-platforms) 页面明确声明“仅支持下表列出的软硬件组合”——**`NVIDIA RTX PRO 6000` 仅开放 `CC (single GPU)`（单卡直通），官方多卡 CC 仅对 `NVIDIA B200` 与 Hopper `PPCIe` 开放**：

![NVIDIA 官方机密计算支持矩阵（Supported Platforms）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/ref-nvidia-supported-platforms.png)

| 官方模式 | 适用形态（[Supported Platforms](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/supported-platforms)） | CPU ↔ GPU | GPU ↔ GPU（[Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)） | 对 6000D 8 卡 TP=8 的结论 |
| --- | --- | --- | --- | --- |
| **Single-GPU CC (SPT)** | Hopper PCIe / **NVIDIA RTX PRO 6000** / B200 | 加密 | 不适用（锁死 `1 CVM = 1 GPU`） | 单卡显存装不下大参数 TP=8 模型 |
| **Hopper PPCIe** | HGX H100 / H200（8 GPU + 4 NVSwitch） | 加密 | 明文走 NVLink（依赖整机底板锁定） | 强依赖 NVSwitch 密闭底板，散卡无此硬件 |
| **Blackwell Multi-GPU CC** | **NVIDIA B200**（NVLink / NVSwitch 平台） | 加密（支持 TEE-I/O） | **原生加密走 NVLink** | 仅支持 B200 NVLink 拓扑，不适用于 6000D PCIe Switch |

因此在无 NVSwitch 的普通 PCIe 8 卡服务器（RTX PRO 6000D）上，存在三道物理与原厂死关：

1. **原厂模式锁死单卡**：官方仅支持 `CC (single GPU)`，不支持 PCIe 散卡多卡 CC 并行。
2. **强制多卡必断 P2P**：一旦开启 GPU CC 与虚拟化强隔离，CPR 显存防火墙与 `ACS=On` 直接掐断卡间 PCIe P2P，跨卡 AllReduce 被迫全部退化为经 SWIOTLB 加密拷贝中转，Decode 吞吐断崖式下跌。
3. **关键加速特性同步禁用**：依据 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)，开启 CC 后同步不支持传统 PCIe P2P、**MIG、MPS 与 GPUDirect RDMA**。

![物理死结：PCIe 散卡（6000D）强行多卡开启 GPU CC 的断裂点](/images/rtx-pro-6000d-multi-gpu-confidential-computing/04-6000d-gpu-cc-deadlock.svg)

**已证伪的替代捷径**：

* **虚拟化底层非直通（CUDA API 转发 / vGPU）**：大模型 Decode 阶段高频发射细粒度 Kernel，跨 VM 转发导致延迟暴涨数倍且 CUDA Graph 失效，业务不可用。
* **软件混淆（词表置换 / 正交旋转 / 最新论文）**：不支持多模态与文生图；开源权重下恶意 Host Root 可直接对齐权重反解混淆矩阵。
* **外挂 FPGA 串联**：旁路插槽无效，必须定制 PCIe Gen5 背板替代 Switch，研发周期与单机成本反超直接采购 HGX。

---

## 三、 行业实证与竞品拆解：字节跳动（火山引擎）Jeddak AICC 方案与价格反推

上述关于 NVIDIA 官方 `SPT 单卡上限` 与 `HGX 8 卡整机锁定` 的硬件边界并非纸面推演——从国内头部商业化 AI 机密计算产品 **字节跳动 / 火山引擎 Jeddak AICC** 公开的架构图与机密模型单元（CU）报价中，可以得到**高度一致的商业实证**。

### 3.1 Jeddak AICC 数据链路架构（端云互信 + 托管 PaaS）

截取自火山引擎官方文档 [《AICC 数据链路架构图》](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cdatalinkarchitecturediagram?lang=zh)：

![火山引擎 Jeddak AICC 数据链路架构图](/images/rtx-pro-6000d-multi-gpu-confidential-computing/ref-volcengine-aicc-arch.png)

* **端侧接入**：手机、PC、车机、应用必须集成火山引擎专有 **AICC SDK**，通过独立受限的 AK/SK 访问云侧 API 网关；先完成 **远程证明** 验签，再通过端云互信链路发送加密推理流量。
* **云侧托管闭环**：云端由 **API 网关** 统一承接，内部集成了远程证明服务、端云互信服务、安全 RAG 服务，以及模型发布/推理与容器服务部署两套流水线；开发/运维人员使用另一组 AK/SK 将私有模型上传至 **火山引擎对象存储 TOS**、服务镜像上传至 **火山引擎镜像仓库**。

### 3.2 机密模型单元报价与底层 GPU 硬件反推

截取自火山引擎官方文档 [《AICC 机密模型单元计费说明》](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cconfidentialmodelunitbilling-instructions?lang=zh)（仅支持包年包月预付费）：

![火山引擎 Jeddak AICC 机密模型单元规格与报价](/images/rtx-pro-6000d-multi-gpu-confidential-computing/ref-volcengine-aicc-pricing.png)

将上表 **三个参数边界（`1.5B` / `32B` / `671B`）** 与 **价格梯度（`¥16,423` / `¥29,625` / `¥196,678`）** 结合显存容量与 NVIDIA GPU CC 硬件约束做交叉反推：

| 规格型号 | 官方报价（元/CU·月） | 模型参数上限 | 反推底层算力与硬件形态 | 反推依据（显存 + 价格线性拆解） |
| --- | ---: | --- | --- | --- |
| **基础版** | **¥16,423** | `模型 ≤ 1.5B` | **高配 CPU TEE（TDX 机密实例）** 或入门级独占单卡 + 全套固定安全控制面 | 1.5B FP16 仅占 ~3GB 显存，但起步价仍高达 ¥1.64 万/月，体现独占机密网关、远程证明、高可用底座（及 GPU CC 禁 MIG 无法切卡）的刚性地板成本。 |
| **高级版** | **¥29,625** | `1.5B < 模型 ≤ 32B` | **1× 96GB/141GB Hopper 单卡 SPT CC**（国内主力为 **单卡 H20-96G / H20-141G**，海外可对应 H100/H200）+ 控制面 | 32B FP16 约 64GB（+ KV Cache ≈ 80–96GB），**刚好装满 1 张 96GB+ 单卡 SPT CC**（`1 CVM = 1 GPU`）；按线性拆解：单卡约 ¥2.39 万/月 + 控制面底座约 ¥0.58 万/月。 |
| **旗舰版** | **¥196,678** | `32B < 模型 ≤ 671B` | **整机 8× HGX Hopper NVSwitch（PPCIe 多卡独占）**：国内大概率为 **8× H20（96GB×8=768GB 或 141GB×8=1,128GB）**，海外可对应 **8× HGX H200 / B200** | ① **`671B` 精准对标 DeepSeek-R1/V3 671B FP8（~671GB 权重）**：8×80GB H100（640GB）与 8×48GB L20（384GB 且不支持 GPU CC）均装不下，必须 8×96GB H20 或 8×141GB H200/H20 整机；② **价格线性验证**：`(196,678 − 29,625) ÷ 7 ≈` **23,865 元/卡·月**，精准匹配“**1 卡 SPT → 8 卡 HGX 整机**”的 7 卡增量（叠加 PaaS 托管与机密溢价）。 |

> **最硬核的商业实证——“32B → 671B 价格断崖”**：火山引擎在 `≤32B（¥2.96万/月）` 与 `≤671B（¥19.67万/月，约 ¥236万/年）` 之间**完全没有 70B / 2 卡 / 4 卡中间档位**，价格一步跃升 **6.64 倍**。这从商业定价层面直接印证了本文第二章的结论：NVIDIA 官方 GPU CC 只有 **单卡 SPT（上限 ~32B）** 和 **8 卡 HGX PPCIe 整机独占（无 2/4 卡切分、禁 MIG）** 两个离散台阶。

### 3.3 字节 Jeddak AICC 方案的核心缺陷与局限

结合其 [架构图](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cdatalinkarchitecturediagram?lang=zh) 与 [计费规则](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cconfidentialmodelunitbilling-instructions?lang=zh)，该方案存在五项明显短板：

1. **中尺寸模型存在极严重的“整机阶跃税”**：业务若只需部署 70B–72B 主流大模型（如 Qwen2.5-72B），因超出 32B 高级版上限，被迫按 **¥196,678/月** 采购 671B 旗舰版整机，算力与显存浪费率极高、TCO 失衡。
2. **黑盒 PaaS 计费与算力 SLA 透明度低**：官方报价页仅给出抽象 `CU` 单价与参数区间，**未披露底层 GPU 型号、卡数、并发数、上下文长度与 TPS/QPM 指标**，且仅支持**包年包月预付费**（到期立即关停、15 天销毁），缺乏按量弹性，客户难以做确定性容量规划。
3. **强云生态与端侧 SDK 深度锁定**：客户端必须集成专有 **AICC SDK**，云侧模型与服务强绑定 **火山引擎 TOS、镜像仓库与 IAM AK/SK**，既难以兼容标准 OpenAI 协议直连，也无法平滑迁移至多云或客户私有化机房。
4. **底层硬件 TCB 与威胁边界披露偏黑盒**：公开架构图停留在业务侧 SDK / API 网关流转层面，未明确披露旗舰版底层是否采用 Hopper PPCIe（意味着机内 NVLink 为明文、仍需信任云厂商物理机房与 NVSwitch）及具体硬件证明范围，透明度弱于 NVIDIA 官方 [Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)。
5. **高昂的固定成本门槛不适合多模型混部**：即便 `≤1.5B` 轻量模型单 CU 也需近 ¥20 万/年，且受 GPU CC 禁用 MIG/MPS 限制，无法在单卡内做多模型硬件隔离混部，多业务线并行上线时成本呈线性膨胀。

---

## 四、 RTX PRO 6000D 架构规避方案（回滚路径）

鉴于全链路 HGX 整机 TEE 存在极高采购/租赁门槛（如上述火山引擎旗舰版已达 ~¥20 万/月·CU），在保留既有 RTX PRO 6000D 硬件的前提下，必须放弃 GPU 侧硬件 TEE，回滚至 **GPU Non-TEE**。以下是两种可行的规避架构对比。

### 4.1 规避方案一：单进程（CPU TEE CVM 内直通 8× Non-TEE GPU）【不推荐】

![规避方案一：单进程（CPU TEE CVM 内直通 8× Non-TEE GPU）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/05-workaround-1-single-process-cvm.svg)

---

### 4.2 规避方案二：双进程解耦（CPU TEE 网关 + 裸金属算力洁净室）【推荐】

![规避方案二：双进程解耦（CPU TEE 网关 + 裸金属洁净室）](/images/rtx-pro-6000d-multi-gpu-confidential-computing/06-workaround-2-dual-process-decoupled.svg)

### 4.3 威胁建模与安全边界（方案二对照 NVIDIA 官方 Threat Model）

相较于 [NVIDIA 官方 Trust and Threat Model](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)（将 Host OS / Hypervisor 完全排除在 TCB 之外），方案二保留了 CPU TEE 对网络入口与核心密钥的硬件保护，将 GPU 推理层回退至“TPM 度量 + 只读无盘洁净室”纵深防御：

| 威胁场景 | 方案二防护结果 | 核心机制 |
| --- | --- | --- |
| **外部黑客 / 网络窃听** | **完全防住** | 端到端 RA-TLS 密文穿透宿主机直达 CPU TEE。 |
| **密钥 / 证书 / 租户凭证窃取** | **完全防住** | 永不离开 CPU TEE 硬件加密内存（TME-MT），Host Root 不可见。 |
| **日常运维偷看** | **完全防住** | 宿主机裁掉 SSH + 只读 OS + 无盘 ZDR + Break-Glass 异常熔断。 |
| **多租户串话** | **逻辑隔离防住** | 网关侧严格鉴权，推理层关闭跨租户 Prefix Caching / KV 缓存复用并保持无落盘（注：无 GPU 硬件级租户隔离）。 |
| **重启篡改镜像 / 植入后门** | **完全防住（启动/加载期）** | UEFI Secure Boot + TPM 2.0 / IMA 启动与加载阶段度量，哈希变动由 CPU TEE 熔断。 |
| **恶意宿主机 Root 主动攻击**<br>*(驱动 Hook / 内存注入 / 物理探针)* | **存在泄露** | **泄露边界**：出 TEE 后进入裸金属内存/显存的推理明文（Prompt / KV Cache，以及闭源场景下的模型权重）。 |

---

## 五、 规避方案的代价与牺牲

在放弃 HGX 全链路 TEE（PPCIe / 多卡 CC）的前提下，两个规避方案均存在必须正视的牺牲：

### 5.1 共同的根本牺牲

1. **牺牲“防恶意宿主机 Root”的终极防线**：推理期间的 Prompt、激活值、KV Cache（以及闭源模型权重）离开 CPU TEE 后即为明文，无法物理防御掌握宿主机最高权限的恶意 Root 或物理探针。
2. **牺牲“芯片原厂免责背书”**：无法通过金融/顶级政企的“全链路硬件机密计算”审计；若推理层发生泄露，合规与法律责任 100% 由服务商承担。

### 5.2 各自独有的代价对比

| 牺牲维度 | 规避方案一（CVM 直通 8 卡） | 规避方案二（双进程解耦·推荐） |
| --- | --- | --- |
| **推理性能（P2P / 延迟）** | **重度牺牲**（VFIO/ACS 导致 P2P 受损 + SWIOTLB 拷贝开销） | **几乎零牺牲**（经 `vsock` 跨界仅传文本，增延迟 < 1ms） |
| **线上排障与运维体验** | 极差（8 卡大 BAR1 + TDX 虚拟化极脆弱，易掉卡挂死） | **重度牺牲**（无 SSH / 无日志 / 禁 CoreDump，排障只能靠外置指标与重建复现） |
| **合规沟通成本** | 中（表面在 CVM 内，但审计一查即露馅） | **中偏高**（存在红色 TEE Exit 断裂线，需向审计解释 TPM 洁净室纵深防御） |
| **额外研发投入** | 中（调优虚拟化直通与驱动） | **中偏高**（需建设 CPU TEE 网关 + TPM/IMA 校验链路 + 不可变 OS 流水线） |

> **核心取舍**：方案一是“既牺牲性能，又没防住显存泄露”；方案二是“用放弃常规 SSH 排障的运维代价，换回 100% 满血推理性能、硬件级密钥保护和可验证的 TPM 合规基线”。

---

## 六、 决策建议与商业分层落地

1. **研发拍板建议**：立即推进 **规避方案二（双进程解耦）**，这是在不采购 HGX 整机（避免承担类似公有云旗舰 CU ~¥20 万/月的整机溢价与生态锁定）前提下的工程安全与性能天花板。
2. **商业分层交付**：
   * **标准 B2B / 政企合规客户（90% 场景）**：主推**方案二**，对外交付“TDX 硬件保密钥 + TPM 可验证无盘洁净室 + 零数据留存（ZDR）”，以显著低于公有云 HGX 机密整机的 TCO 承接 70B–671B 全模态推理。
   * **顶级金融 / 强零信任客户（明确要求防云厂商 Root 与芯片原厂免责）**：不在 6000D 上做无效软件魔改，直接提供两套高阶选项——**云端溢价采购 HGX 全链路 TEE（PPCIe / 多卡 CC）**，或将方案二封装为**私有化黑盒一体机**进驻客户自有安全机房。

---

### 参考资料（官方文档）

1. **NVIDIA 技术白皮书（架构全景）**：[NVIDIA Secure AI with Blackwell and Hopper GPUs (WP-12554-001)](https://docs.nvidia.com/nvidia-secure-ai-with-blackwell-and-hopper-gpus-whitepaper.pdf)
2. **NVIDIA 官方威胁模型（信任边界与排除项）**：[Trust and Threat Model | NVIDIA Confidential Computing](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/threat-model)
3. **NVIDIA 官方支持矩阵（RTX PRO 6000 / B200 / Hopper）**：[Supported Platforms | NVIDIA Confidential Computing](https://docs.nvidia.com/confidential-computing/virtual-machines/dev/supported-platforms)
4. **火山引擎 Jeddak AICC 架构图**：[AICC 数据链路架构图 | 火山引擎文档](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cdatalinkarchitecturediagram?lang=zh)
5. **火山引擎 Jeddak AICC 计费说明**：[AICC 机密模型单元计费说明 | 火山引擎文档](https://docs.volcengine.com/docs/jeddak-aicc/ai-c-cconfidentialmodelunitbilling-instructions?lang=zh)
