# SPI 主机收发模块（Mode 0）+ 仿真/综合/Web 验证平台

面向「板卡共用 SPI 总线上 SRAM 连读、读端来不及取数」场景的可综合 SPI 主机，
配套 Icarus Verilog 仿真、Yosys 锁存器审计和 FastAPI（Docker Compose）验证服务。

## 1. 目录结构

```
rtl/spi_master.v        可综合 SPI 主机（唯一 RTL 设计）
sim/tb_spi_master.v     Icarus 测试平台：SRAM 从机模型 + 4 类用例 + 自检/波形
synth/synth.ys          Yosys 综合脚本（含锁存器硬断言）
scripts/run_sim.sh      编译+跑仿真，产出 trace/VCD/summary
scripts/run_synth.sh    综合+双重锁存器审计
api/main.py             FastAPI：触发仿真/综合，返回逐拍 JSON 波形
requirements.txt        Python 依赖
Dockerfile              debian:bookworm-slim + iverilog + yosys + FastAPI
docker-compose.yml      一键启动，端口 8000，结果目录挂载到宿主
results/                仿真与综合产物（trace.txt / wave.vcd / *.log / 网表）
```

## 2. RTL 实现要点（`rtl/spi_master.v`）

- **Mode 0（CPOL=0/CPHA=0）**：SCLK 空闲低电平；MOSI 在 SCLK 下降沿更新，
  MISO 在 SCLK 上升沿采样；每字节 8 位、MSB 先发。
- **帧**：`req_len` 取 1～8；帧内 `spi_cs_n` 全程拉低，帧间经 `S_GAP` 回高。
  起始有一个 `S_LEAD` 安静半周期，保证首位 MOSI 在首个上升沿前稳定。
- **接收缓冲**：显式 8 深度环形寄存器堆 `mem[0:7]` + 读写指针 + `fifo_count`，
  跨帧最多缓存 8 个未取字节。队头组合读出，`rx_valid/rx_data` 在
  `rx_ready` 握手前保持不变；握手当拍出队。
- **背压（核心需求）**：仅当缓冲有空位才接受帧请求（`req_ready` 在请求通道
  反压）。帧内若在字节边界发现缓冲将满，进入 `S_WAIT`：**CS 保持低、SCLK
  停在低电平、停在字节之间**；读端取走一个字节后从断点继续发完当前帧。
  SCLK 永不在字节中途停止。
- **复位**：同步复位 `rst_n`，帧中复位立即终止传输、清空缓冲（count=0、
  valid=0）、CS 回高、SCLK 回低、FSM 回 IDLE。
- **无锁存器**：全部时序逻辑在带完整复位分支的 `always @(posedge clk)` 中；
  两个组合块（`req_ready`、`rx_valid/rx_data`）都有全路径默认赋值。

### 调试中修正的两个真实 RTL 缺陷
1. 字节边界下降沿未推进 MOSI 移位，导致下一字节首位错位 —— 已在边界统一移位。
2. 组字时用 `{rx_shift[6:0], miso}` 拼「更新前」的移位寄存器，残留上一字节
   位，使收字循环左移 1 位 —— 改为在第 8 个上升沿后直接寄存完整的 `rx_shift`。

## 3. 测试用例（`sim/tb_spi_master.v`，共 57 项断言）

测试平台内置一个 SPI SRAM 风格从机：MOSI 在上升沿移入（MSB 优先），
收到读命令 `0x03`+地址后，在下降沿把 `sram_mem[addr..]` 依次驱动到 MISO
（`mem[i]=i`，期望值直观）；CS 高→低复位命令通道。从机全部用 NBA 驱动，
避免与主机同沿采样竞争。

| 场景 | 覆盖点 |
|---|---|
| 1/2 背靠背帧 | 1 字节帧（恰好 8 个 SCLK 沿、1 次 CS）+ 8 字节帧（64 沿、第 2 次 CS）；CS 帧间回高、SCLK 空闲低；数据 0x10..0x15 按序交付 |
| 3 跨帧积压停读/恢复 | 读端停取→缓冲填满 8；第二帧请求在请求通道被反压（ready=0、不发新 CS）；取走 1 字节后第二帧启动并在字节间停钟（CS 低/SCLK 低/无 SCLK 沿）；读端恢复后发完，16 字节严格按序 |
| 4 帧中复位 | 传输途中拉低复位：CS 回高、SCLK 回低、缓冲清空、FSM 回 IDLE、无后续 SCLK 沿、无陈旧握手；复位后新帧正常 |

另有全局看门狗：CS 为高期间 SCLK 不得为高。

## 4. 实测结果

### 4.1 仿真（Icarus Verilog 11.0）
`./scripts/run_sim.sh` → `checks=57 errors=0`，`RESULT: PASS`。
产物：`results/trace.txt`（1808 拍逐拍 CS/SCLK/MOSI/MISO + req/rx 握手 +
FIFO 计数 + FSM 状态）、`results/wave.vcd`、`results/console.txt`。

停钟窗口实测片段（`state=4` 即 S_WAIT，CS 低、SCLK 低、缓冲满、读端未取）：
```
t=11915000 cyc=1192 cs=0 sclk=0 ... rxv=1 rxd=0x00 rxrdy=0 fcnt=8 state=4
t=11925000 cyc=1193 cs=0 sclk=0 ... rxv=1 rxd=0x00 rxrdy=0 fcnt=8 state=4
```

### 4.2 综合（Yosys 0.23，generic 工艺）
`./scripts/run_synth.sh` → `SYNTH_RESULT=PASS`。
- Yosys 内 `select -assert-max 0 t:$_DLATCH*` 硬断言通过；
- 门级网表二次 grep：`NETLIST_LATCH_CELLS=0`、`NETLIST_DFF_CELLS=21`
  （`$dffe`×8、`$sdff`×3、`$sdffe`×10），其余为 `$and/$mux/$eq/...` 组合单元；
- `check -assert` 通过，进程数 0（全部映射为 FF + 门）。
- 另用一个故意写 `always @(*) if(en) q=d;` 的反例验证：该断言确实会
  非零退出并报告 `Latch inferred`，证明审计有效。

## 5. FastAPI / Docker Compose

```bash
docker compose up --build
# 浏览器打开 http://localhost:8000/docs
```
- `POST /api/run-sim`：跑 Icarus SRAM 连读用例，返回逐拍总线/握手 JSON
  （支持 `start_cycle`/`limit`/`events_only` 窗口化，及场景分段）。
- `POST /api/run-synth`：跑 Yosys 综合并返回锁存器/触发器计数。
- `GET /api/health`：报告 iverilog/vvp/yosys 可用性。

> 本交付环境无 Docker 守护进程、无 root，因此把 Debian 的 iverilog/yosys
> `.deb` 解包到 `~/opt/eda`，并用 Python venv 实测了同一 FastAPI 应用
> （`/docs`、两个 POST 端点均返回 HTTP 200，结果与命令行一致）。Dockerfile
> 与 compose 在有 Docker 的环境可直接构建运行，未在本机实跑。

## 6. 未完成项 / 局限

1. **Docker 未在本机构建实跑**：环境无 Docker 权限；Dockerfile/compose 仅经
   静态核对，FastAPI 本体用 venv 实测通过。
2. **通用工艺综合**：Yosys 用 generic 单元验证「无锁存器/可综合」，未绑定
   具体 FPGA/标准单元 `.lib`，未做时序收敛（STA）或面积/频率优化。
3. **单一 SPI 从设备模型**：测试平台只建了一个 SRAM 风格从机，未覆盖多从机
   、CPHA/CPOL 其它模式（本设计固定 Mode 0）。
4. **SCLK 频率**：由 `CLK_DIV` 参数决定半周期时钟数，未做跨时钟域/异步
   MISO 亚稳态同步（默认 MISO 与控制器同源同步）。
5. 请求通道未加 `ready` 背压下的多帧硬件排队队列：当前靠上游保持
   `req_valid`，缓冲满时在 IDLE 反压；若需要自动排队多帧需另加输入 FIFO。
