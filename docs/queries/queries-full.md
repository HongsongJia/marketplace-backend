# 查询：完整版

6 张表，买车由流程引擎一步一步做。前期的版本见 [queries-phase-1-2.md](queries-phase-1-2.md)。

## 用到的表

```text
seller(id, name, weight)
listing(id, seller_id, title, status, posted_at)
price_history(listing_id, effective_at, price_cents)
purchase_order(id, listing_id, buyer_email, status, final_price_cents,
               idempotency_key, created_at, completed_at)
workflow(id, seller_id, order_id, status, current_step, next_run_at, attempt,
         lease_owner, lease_until, fencing_token, created_at)
workflow_step(workflow_id, step_name, result, finished_at)

-- 在 partner-sim 自己的数据库里
charge(id, order_id, amount_cents, charged_at)
refund(id, order_id, amount_cents, refunded_at)
```

表之间的关系见[完整 ER 图](../diagrams/er/full/er-full.svg)。

## 符号

- `⋈` 是自然连接，按所有同名的列匹配。连接前先投影或改名，避免多匹配了不该匹配的列，比如每张表都有的 `id` 和 `status`。
- `ρ new/old` 是改名。`g γ a ← AGG(x)` 是按 `g` 分组再汇总。
- `γ` 左边没有分组列时，汇总整个关系，**总是得到一行**：没有数据时 `COUNT` 是 0，`AVG` 是 `NULL`。
- `DAYS(a − b)` 是两个时间相差的天数。
- `targetListing`、`queryTime` 这类不是列名的词是参数。
- 改数据的操作关系代数表达不了，所以写成事务伪代码。`:name` 是参数，`v_name` 是临时变量。

| 编号 | 做什么 | 类型 | 和前期比 |
|---|---|---|---|
| Q1 | 查一辆车和当前价格 | 查询 | 不变 |
| Q2 | 卖家报表 | 查询 | 不变 |
| Q3 | 对账：重复扣款、卡住的车、没结果的付款 | 查询 | 扩充 |
| Q4 | 查流程进度 | 查询 | 新增 |
| T1 | 下单并登记流程 | 事务 | 锁车移到 T4，加了流程和防重复编号 |
| T2 | 领取任务 | 事务 | 新增 |
| T3 | 保存进度 | 事务 | 新增 |
| T4 | 锁车 | T3 里的业务修改 | 变成流程的一步 |
| T5 | 完成交易 | T3 里的业务修改 | 变成流程的一步 |

## 查询

### Q1 查一辆车和当前价格

`GET /listings/{id}`，用到 `listing`、`price_history`。

参数：`targetListing`，`queryTime`（现在的时间）。

```math
\begin{aligned}
\text{Car} &= \rho_{\text{listing\_id}/\text{id}}\big(\pi_{\text{id},\, \text{seller\_id},\, \text{title},\, \text{status}}\big(\sigma_{\text{id} = \text{targetListing}}\big(\text{listing}\big)\big)\big) \\[1.2ex]
\text{H} &= \sigma_{\text{listing\_id} = \text{targetListing} \wedge \text{effective\_at} \leq \text{queryTime}}\big(\text{price\_history}\big) \\[1.2ex]
\text{Latest} &= {}_{\text{listing\_id}}\gamma_{\text{latest\_at} \leftarrow \text{MAX} (\text{effective\_at})}\big(\text{H}\big) \\[1.2ex]
\text{CurrentPrice} &= \pi_{\text{listing\_id},\, \text{price\_cents}}\big(\text{H} \bowtie \rho_{\text{effective\_at}/\text{latest\_at}}\big(\text{Latest}\big)\big) \\[1.2ex]
\text{Q1} &= \text{Car} \bowtie \text{CurrentPrice}
\end{aligned}
```

- `H` 是已经生效的价格。先找出最晚的生效时间，再连回去取那一行的价格。不能直接用 `MAX(price_cents)`，最高价不等于最新价。
- 结果为空，说明没有这辆车，接口返回 404。

### Q2 卖家报表

`GET /sellers/{id}/report`，用到 `listing`、`price_history`、`purchase_order`。这条最重，用来制造过载。

参数：`targetSeller`，时间段 `periodStart`、`periodEnd`（包含开始，不包含结束）。

```math
\begin{aligned}
\text{Posted} &= \rho_{\text{listing\_id}/\text{id}}\big(\pi_{\text{id},\, \text{status},\, \text{posted\_at}}\big(\sigma_{\text{seller\_id} = \text{targetSeller} \wedge \text{periodStart} \leq \text{posted\_at} < \text{periodEnd}}\big(\text{listing}\big)\big)\big) \\[1.2ex]
\text{H} &= \pi_{\text{listing\_id}}\big(\text{Posted}\big) \bowtie \text{price\_history} \\[1.2ex]
\text{First} &= {}_{\text{listing\_id}}\gamma_{\text{first\_at} \leftarrow \text{MIN} (\text{effective\_at})}\big(\text{H}\big) \\[1.2ex]
\text{InitialPrice} &= \rho_{\text{initial\_price}/\text{price\_cents}}\big(\pi_{\text{listing\_id},\, \text{price\_cents}}\big(\text{H} \bowtie \rho_{\text{effective\_at}/\text{first\_at}}\big(\text{First}\big)\big)\big) \\[1.2ex]
\text{Sales} &= \pi_{\text{listing\_id},\, \text{final\_price\_cents},\, \text{completed\_at}}\big(\sigma_{\text{status} = \text{'COMPLETED'}}\big(\text{purchase\_order}\big)\big) \\[1.2ex]
\text{SaleInfo} &= \pi_{\text{listing\_id},\, \text{posted\_at}}\big(\text{Posted}\big) \bowtie \text{Sales} \bowtie \text{InitialPrice} \\[1.2ex]
\text{PerSale} &= \pi_{\text{listing\_id},\, \text{days\_to\_sale} \leftarrow \text{DAYS} (\text{completed\_at} - \text{posted\_at}),\, \text{reduction} \leftarrow \text{initial\_price} - \text{final\_price\_cents}}\big(\text{SaleInfo}\big) \\[1.2ex]
\text{OnSale} &= \gamma_{\text{active\_count} \leftarrow \text{COUNT} (\text{listing\_id})}\big(\sigma_{\text{status} = \text{'AVAILABLE'} \vee \text{status} = \text{'RESERVED'}}\big(\text{Posted}\big)\big) \\[1.2ex]
\text{Withdrawn} &= \gamma_{\text{withdrawn\_count} \leftarrow \text{COUNT} (\text{listing\_id})}\big(\sigma_{\text{status} = \text{'WITHDRAWN'}}\big(\text{Posted}\big)\big) \\[1.2ex]
\text{Sold} &= \gamma_{\text{sold\_count} \leftarrow \text{COUNT} (\text{listing\_id}),\, \text{avg\_days\_to\_sale} \leftarrow \text{AVG} (\text{days\_to\_sale}),\, \text{avg\_reduction} \leftarrow \text{AVG} (\text{reduction})}\big(\text{PerSale}\big) \\[1.2ex]
\text{Q2} &= \text{OnSale} \times \text{Withdrawn} \times \text{Sold}
\end{aligned}
```

- 按上架时间选车，看的是现在的状态。所以在 `periodEnd` 之后才卖掉的车也算已售。
- `RESERVED` 还没有成交，算在售。
- `PerSale` 保留 `listing_id`，避免两笔数字相同的成交被合并成一笔。
- 三个汇总都没有分组列，各得一行，所以用 `×` 拼成一行。没有成交时，`sold_count` 是 0，两个平均值是 `NULL`。

### Q3 对账

每次故障测试后运行，要等所有流程都结束再查，否则正在进行的订单也会被算进来。

`charge` 和 `refund` 在 partner-sim 的数据库里，实际做法是两边各查一份编号，再由脚本比较。

**重复扣款**：同一张订单扣了不止一次。

```math
\begin{aligned}
\text{PerOrder} &= {}_{\text{order\_id}}\gamma_{\text{charge\_count} \leftarrow \text{COUNT} (\text{id})}\big(\text{charge}\big) \\[1.2ex]
\text{Duplicate} &= \sigma_{\text{charge\_count} > 1}\big(\text{PerOrder}\big)
\end{aligned}
```

**卡住的车**：车锁着，却没有进行中的流程。

```math
\begin{aligned}
\text{Reserved} &= \rho_{\text{listing\_id}/\text{id}}\big(\pi_{\text{id}}\big(\sigma_{\text{status} = \text{'RESERVED'}}\big(\text{listing}\big)\big)\big) \\[1.2ex]
\text{Running} &= \pi_{\text{order\_id}}\big(\sigma_{\text{status} = \text{'READY'} \vee \text{status} = \text{'RUNNING'}}\big(\text{workflow}\big)\big) \\[1.2ex]
\text{InProgress} &= \pi_{\text{listing\_id}}\big(\rho_{\text{order\_id}/\text{id}}\big(\pi_{\text{id},\, \text{listing\_id}}\big(\text{purchase\_order}\big)\big) \bowtie \text{Running}\big) \\[1.2ex]
\text{Stuck} &= \text{Reserved} - \text{InProgress}
\end{aligned}
```

**钱扣了却没有结果**：既没完成，也没退款。

```math
\begin{aligned}
\text{Paid} &= \pi_{\text{order\_id}}\big(\text{charge}\big) \\[1.2ex]
\text{Completed} &= \rho_{\text{order\_id}/\text{id}}\big(\pi_{\text{id}}\big(\sigma_{\text{status} = \text{'COMPLETED'}}\big(\text{purchase\_order}\big)\big)\big) \\[1.2ex]
\text{Refunded} &= \pi_{\text{order\_id}}\big(\text{refund}\big) \\[1.2ex]
\text{Unsettled} &= \text{Paid} - \text{Completed} - \text{Refunded}
\end{aligned}
```

三个结果都应该是空的。

### Q4 查流程进度

`GET /workflows/{id}`，用到 `workflow`。参数：`targetWorkflow`。

```math
\begin{aligned}
\text{Q4} &= \pi_{\text{id},\, \text{status},\, \text{current\_step}}\big(\sigma_{\text{id} = \text{targetWorkflow}}\big(\text{workflow}\big)\big)
\end{aligned}
```

- 结果为空，接口返回 404。

## 事务

### T1 下单并登记流程

`POST /purchases`。订单和流程一起写入，然后立刻返回 202，用户不用等。

```sql
PROCEDURE StartPurchase(:listing_id, :buyer_email, :idempotency_key)
BEGIN TRANSACTION
  v_seller_id <- 从 listing 查这辆车的卖家
  IF 没有这辆车: ROLLBACK; RETURN 404

  v_price <- Q1 的 CurrentPrice

  INSERT INTO purchase_order
    (listing_id, buyer_email, status, final_price_cents, idempotency_key)
  VALUES (:listing_id, :buyer_email, 'PENDING', v_price, :idempotency_key)

  INSERT INTO workflow (seller_id, order_id, status, current_step, next_run_at)
  VALUES (v_seller_id, 新订单的 id, 'READY', '锁车', now())
COMMIT
RETURN 202 和流程的 id

ON UNIQUE VIOLATION:
  ROLLBACK
  IF 已有订单用了 :idempotency_key: RETURN 202 和那张订单的流程 id   -- 重复提交
  ELSE: RETURN 409                                                  -- 车已有有效订单
```

- 违反唯一约束时，**先按编号查**。同一个请求重复提交，会同时撞上"编号重复"和"车已有订单"，不能直接返回 409。
- 这里靠唯一约束，不靠先查再插。两个请求同时到达时，先查再插会有空隙。
- 车已撤回的情况由 T4 发现：锁不住，流程就取消订单。

### T2 领取任务

多台服务器同时领，也不会拿到同一个。

可以领的任务有两种：到时间的，以及上一个主人租约过期的。

```sql
PROCEDURE ClaimWork(:worker, :batch, :per_seller)
BEGIN TRANSACTION
  picked <- SELECT id FROM workflow
            WHERE (status = 'READY'   AND next_run_at <= now())
               OR (status = 'RUNNING' AND lease_until <  now())
            按卖家轮流，每个卖家最多 :per_seller 个，总共最多 :batch 个
            FOR UPDATE SKIP LOCKED

  UPDATE workflow
  SET status = 'RUNNING',
      lease_owner   = :worker,
      lease_until   = now() + 30 秒,
      fencing_token = fencing_token + 1,
      attempt       = attempt + 1
  WHERE id IN picked
  RETURNING 所有列
COMMIT
```

- `SKIP LOCKED`：别人正在领的行直接跳过，不等。
- 阶段 3 只有第一种任务，没有租约和接手编号。阶段 4 加上第二种，阶段 5 才按卖家轮流。
- 不含轮流的完整 SQL 在[设计文档 2.4](../design.md#24-最关键的两条-sql)。

### T3 保存进度

一步做完后执行。进度和这一步的业务修改在同一个事务里。

```sql
PROCEDURE SaveProgress(:workflow_id, :token, :step, :outcome)
BEGIN TRANSACTION
  -- 先确认任务还归我。顺便锁住这一行
  UPDATE workflow
  SET status       = 做完最后一步: 'DONE'；彻底失败: 'FAILED'；其他: 'READY',
      current_step = 进入下一步: 下一步的名字；其他: 不变,
      next_run_at  = 等待或重试: 以后的时间；其他: now(),
      attempt      = 重试: 不变；其他: 0,
      lease_owner  = NULL,
      lease_until  = NULL
  WHERE id = :workflow_id AND status = 'RUNNING' AND fencing_token = :token
  IF 0 rows: ROLLBACK; RETURN '已被别人接手'

  执行这一步的业务修改（T4、T5，或者取消订单并释放车辆）

  IF 这一步做完了:
    INSERT INTO workflow_step (workflow_id, step_name, result)
    VALUES (:workflow_id, :step, :outcome)
COMMIT
```

- 改到 0 行，说明任务已经被接手，整个事务回滚，业务修改也不会留下。
- 等待和重试都不写 `workflow_step`，因为这一步还没做完。

### T4 锁车

流程的第一步，在 T3 的事务里执行。

```sql
UPDATE listing SET status = 'RESERVED'
WHERE id = :listing_id AND status = 'AVAILABLE'
IF 0 rows:
  UPDATE workflow SET status = 'FAILED' WHERE id = :workflow_id
  UPDATE purchase_order SET status = 'CANCELLED' WHERE id = :order_id
  不写 workflow_step，直接 COMMIT
```

- 锁车失败时**只取消订单，不要释放车辆**。车不是这个流程锁的。

### T5 完成交易

流程的最后一步，在 T3 的事务里执行，流程同时变成 `DONE`。

```sql
UPDATE listing SET status = 'SOLD'
WHERE id = :listing_id AND status = 'RESERVED'
IF 0 rows: ROLLBACK，记错误日志

UPDATE purchase_order SET status = 'COMPLETED', completed_at = now()
WHERE id = :order_id AND status = 'PENDING'
IF 0 rows: ROLLBACK，记错误日志
```

- 正常不会改到 0 行。真出现了说明别处有错，要报警，不能当成普通重试。
- T3 里加锁的顺序固定是 `workflow`、`listing`、`purchase_order`，避免死锁。
- 付款和过户在这之前已经由外部服务完成，它们靠固定编号防重复，不归这个事务管。
