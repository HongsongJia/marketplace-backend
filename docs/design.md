# 设计文档：抗过载、可断点续跑的多卖家交易后端

> Multi-tenant marketplace backend that isolates noisy sellers under overload and resumes in-flight workflows after server crashes.

要做到什么见[需求文档](requirements.md)，这里写怎么做。

状态：设计稿，只有项目骨架，功能还没有写。文中的 SQL 和配置还没运行过。标了"起始值"的数字是建议，压测后再调。

## 1. 要解决什么

| 编号 | 问题 | 做完后要能证明什么 |
|---|---|---|
| 问题 1 | 一个大卖家的重查询拖慢所有卖家 | 大卖家猛发重查询时，其他卖家的 p99 基本不受影响 |
| 问题 2 | 买车流程很长，把线程占满，短请求也进不来 | 几千个流程同时进行时，短请求照常响应 |
| 问题 3 | 服务器崩溃，做到一半的流程丢失 | 崩溃后流程从上次完成的步骤继续，不重复扣款 |

**不做**：前端、真实登录、真实支付、推荐、搜索引擎、微服务拆分。付款、验车、过户由一个模拟服务代替。

## 2. 系统结构

下图是阶段 5 做完后的样子，也就是完整系统。六个阶段各自的图都在 `diagrams/architecture/` 里，蓝色表示该阶段新增或改动的部分。

![完整系统架构图](diagrams/architecture/phase-5.svg)

**为什么问题 2 和 3 用同一个引擎解决**：流程进度存进数据库后，等待时不用占线程，崩溃后也有地方可查。

**partner-sim 必须是独立进程，并自己记账**：应用被杀掉时它还活着，才能事后对账，数出有没有重复扣款。

### 2.1 接口

| 接口 | 类型 | 说明 |
|---|---|---|
| `GET /listings/{id}` | 短、轻 | 查一辆车 |
| `GET /sellers/{id}/report` | 短、重 | 一段时间内的售出、撤回、在售数量，平均卖出天数和平均降价。用来制造过载 |
| `POST /purchases` | 长流程入口 | 带 `Idempotency-Key`，返回 202 和流程编号 |
| `GET /workflows/{id}` | 短、轻 | 查流程进度 |

卖家身份用请求头 `X-Seller-Id` 模拟。

### 2.2 买车流程

```
锁车 → 申请验车 → 等验车结果 → 付款 → 过户 → 完成
                      │                   │
                  不合格：释放车辆     彻底失败：退款并释放车辆
```

每一步只返回三种结果：**进入下一步**、**等到某个时间再来**、**失败**。"等验车结果"每次只查一下就放开线程，没好就约定下次再查。

### 2.3 主要的表

一共 6 张。前四张存业务，后两张存流程进度。

![完整 ER 图](diagrams/er/full/er-full.svg)

| 表 | 存什么 | 说明 |
|---|---|---|
| `seller` | 卖家 | `weight` 决定公平排队时分到多少 |
| `listing` | 上架的车 | `status` 是 `AVAILABLE`、`RESERVED`、`SOLD`、`WITHDRAWN` |
| `price_history` | 每次改价 | 只加新行，不改旧行。第一行的 `effective_at` 等于 `posted_at` |
| `purchase_order` | 买车订单 | `final_price_cents` 下单时就定下来，之后改价不影响 |
| `workflow` | 流程走到哪一步 | 一张订单最多一个流程 |
| `workflow_step` | 已完成的步骤和结果 | 主键是流程编号加步骤名，一步只记一次 |

阶段 1 只建前四张，见[阶段 1 的 ER 图](diagrams/er/phase-1/er-phase-1.svg)。`workflow` 的 `lease_owner`、`lease_until`、`fencing_token` 到阶段 4 才加。

ER 图表示不了的规则：

- `workflow.status` 只有 `READY`、`RUNNING`、`DONE`、`FAILED`。"等待"就是 `READY` 加一个未来的 `next_run_at`。
- 同一辆车只允许一张有效订单，用部分唯一索引保证。已取消的订单不算。
- 每辆车至少有一行价格。上架和写初始价放在同一个事务里。
- 订单的卖家由 `listing_id` 就能查到，所以 `purchase_order` 不存 `seller_id`。`workflow` 特意多存一份，领取任务时才能直接按卖家轮流，不用关联两张表。

### 2.4 最关键的两条 SQL

全部查询和事务见[阶段 1 到 2](queries/queries-phase-1-2.md)和[完整版](queries/queries-full.md)。

**领取任务**。多台服务器同时领也不会拿到同一个；上一个主人的租约过期后，别人可以接手。

```sql
WITH picked AS (
  SELECT id FROM workflow
  WHERE (status = 'READY'   AND next_run_at <= now())
     OR (status = 'RUNNING' AND lease_until <  now())
  ORDER BY next_run_at
  LIMIT :batch
  FOR UPDATE SKIP LOCKED
)
UPDATE workflow w
SET status = 'RUNNING',
    lease_owner = :worker,
    lease_until = now() + interval '30 seconds',
    fencing_token = fencing_token + 1,
    attempt = attempt + 1
FROM picked
WHERE w.id = picked.id
RETURNING w.*;
```

**保存进度**。和这一步的业务数据放在同一个事务里。更新到 0 行，说明任务已被别人接手，必须整体回滚。

```sql
UPDATE workflow
SET current_step = :next_step, status = 'READY', next_run_at = :run_at,
    lease_owner = NULL, lease_until = NULL, attempt = 0
WHERE id = :id AND status = 'RUNNING' AND fencing_token = :token;
```

### 2.5 怎么防止重复扣款

接手编号（`fencing_token`）只能保护我们自己的数据库，管不到外部付款。所以付款还要带一个**固定的唯一编号**：`流程编号 + 步骤名`。重试和接手都用同一个编号，partner-sim 据此去重。

| 崩溃发生在 | 恢复后会怎样 |
|---|---|
| 付款之前 | 重新付款，只扣一次 |
| **付款之后、保存进度之前** | 用同一个编号再发一次，对方返回上次的结果 |
| 保存进度之后 | 直接做下一步 |

中间那种最危险，测试必须专门覆盖。这套做法依赖对方支持去重，所以不要对外说"exactly-once"。

### 2.6 准入控制

1. 每个卖家一个有长度上限的队列，满了返回 429。
2. 各卖家轮流放行。重查询先按估计值扣额度，做完再按实际数据库耗时补扣。
3. 同时执行的请求数有上限：短请求的数据库延迟超标就乘 0.9，正常且上限用满就加 1（起始值）。
4. 排队超过期限就返回 503 和 `Retry-After`。
5. 流程引擎使用单独的数据库连接池，避免和短请求互相抢。

排队的请求也在等，不能让它占住有限的线程，所以这一阶段要打开虚拟线程。已知限制：并发上限是每个实例各算各的。

### 2.7 主要取舍

| 决定 | 理由 | 放弃了什么 |
|---|---|---|
| PostgreSQL，不用 MySQL | `RETURNING` 和部分索引让领取任务更简单 | 更新频繁的表要留意清理 |
| 价格只存在 `price_history` | 当前价和历史价不会对不上 | 查当前价要多查一张表 |
| 手写 SQL（`JdbcClient`），不用 JPA | 锁和条件更新是核心，要看得见 | 多写一些映射代码 |
| 自己写引擎，不用 Temporal | 流程恢复是这个项目要研究的核心 | 功能少很多 |
| 数据库当队列，不用 Kafka | 进度和任务在同一个事务里，不会不一致 | 吞吐上限受数据库限制 |
| 虚拟线程作为对照组 | 它能缓解占满线程，但不能恢复进度，也不增加数据库连接 | 无 |

## 3. 六个阶段

| 阶段 | 做什么 | 新装 | 任务数 |
|---|---|---|---|
| 1 | 跑通最小后端 | Spring Boot、Flyway、PostgreSQL 容器 | 7 |
| 2 | 复现三个故障，留下"改进前"数字 | k6、Prometheus、Grafana | 8 |
| 3 | 流程引擎，单机版 | Testcontainers | 7 |
| 4 | 崩溃恢复，多机版 | Toxiproxy、JaCoCo | 8 |
| 5 | 准入控制 | 不装 | 7 |
| 6 | 部署到 AWS，重测 | 只在 AWS 上建资源 | 7 |

**规则**：每个阶段只装当阶段要用的东西；上一阶段没验收通过，不进下一阶段。

## 4. 实验怎么做才可信

- 压测用固定到达速率（k6 的 `constant-arrival-rate`）。否则系统一慢，压测也跟着变慢，延迟会显得偏低。
- 改进前后用同一份数据、同一负载、同一机器配置。
- 不只报 p99，也要报成功率。靠拒绝大量请求换来的低延迟不算改进。
- 崩溃测试要写明注入次数。"0 次重复"必须和"N 次崩溃"一起出现。

## 5. 暂时不加的东西

| 技术 | 什么情况下再考虑 |
|---|---|
| Redis | 需要多个实例共享同一个卖家配额 |
| Kafka | 有其他系统需要订阅订单事件 |
| Kubernetes | 需要跨很多台机器调度，且前六个阶段都做完 |
| Temporal | 不引入，只在 README 里和自己的引擎做对比 |
