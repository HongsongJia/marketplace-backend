# 查询：阶段 1 到 2

这时只有 4 张业务表，买车还是从头等到尾的同步写法。完整版见 [queries-full.md](queries-full.md)。

## 用到的表

```text
seller(id, name, weight)
listing(id, seller_id, title, status, posted_at)
price_history(listing_id, effective_at, price_cents)
purchase_order(id, listing_id, buyer_email, status, final_price_cents,
               idempotency_key, created_at, completed_at)

-- 在 partner-sim 自己的数据库里
charge(id, order_id, amount_cents, charged_at)
```

表之间的关系见[阶段 1 的 ER 图](../diagrams/er/phase-1/er-phase-1.svg)。

## 符号

- `⋈` 是自然连接，按所有同名的列匹配。连接前先投影或改名，避免多匹配了不该匹配的列，比如每张表都有的 `id` 和 `status`。
- `ρ new/old` 是改名。`g γ a ← AGG(x)` 是按 `g` 分组再汇总。
- `γ` 左边没有分组列时，汇总整个关系，**总是得到一行**：没有数据时 `COUNT` 是 0，`AVG` 是 `NULL`。
- `DAYS(a − b)` 是两个时间相差的天数。
- `targetListing`、`queryTime` 这类不是列名的词是参数。
- 改数据的操作关系代数表达不了，所以写成事务伪代码。`:name` 是参数，`v_name` 是临时变量。

| 编号 | 做什么 | 类型 | 阶段 |
|---|---|---|---|
| Q1 | 查一辆车和当前价格 | 查询 | 1 |
| Q2 | 卖家报表 | 查询 | 1 |
| Q3 | 崩溃后检查：卡住的车、没结果的付款 | 查询 | 2 |
| T1 | 锁车并下单 | 事务 | 2 |
| T2 | 完成交易 | 事务 | 2 |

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

### Q3 崩溃后检查

阶段 2 用它数出"改进前"坏了多少。重启应用后运行。

参数：`restartTime`，应用重启的时间。

**卡住的车**：重启前就锁住，订单还停在 `PENDING`。同步版的进度只在内存里，重启后没有人会接着做。

```math
\begin{aligned}
\text{Reserved} &= \rho_{\text{listing\_id}/\text{id}}\big(\pi_{\text{id}}\big(\sigma_{\text{status} = \text{'RESERVED'}}\big(\text{listing}\big)\big)\big) \\[1.2ex]
\text{Pending} &= \rho_{\text{order\_id}/\text{id}}\big(\pi_{\text{id},\, \text{listing\_id},\, \text{created\_at}}\big(\sigma_{\text{status} = \text{'PENDING'} \wedge \text{created\_at} < \text{restartTime}}\big(\text{purchase\_order}\big)\big)\big) \\[1.2ex]
\text{Stuck} &= \text{Reserved} \bowtie \text{Pending}
\end{aligned}
```

**钱扣了，订单却没完成**：`charge` 在 partner-sim 的数据库里，实际做法是两边各查一份编号，再由脚本相减。

```math
\begin{aligned}
\text{Paid} &= \pi_{\text{order\_id}}\big(\text{charge}\big) \\[1.2ex]
\text{Completed} &= \rho_{\text{order\_id}/\text{id}}\big(\pi_{\text{id}}\big(\sigma_{\text{status} = \text{'COMPLETED'}}\big(\text{purchase\_order}\big)\big)\big) \\[1.2ex]
\text{Unsettled} &= \text{Paid} - \text{Completed}
\end{aligned}
```

## 事务

### T1 锁车并下单

两个人同时买同一辆车时，只有一个人能把 `AVAILABLE` 改成 `RESERVED`。

```sql
PROCEDURE ReserveAndOrder(:listing_id, :buyer_email)
BEGIN TRANSACTION
  UPDATE listing SET status = 'RESERVED'
  WHERE id = :listing_id AND status = 'AVAILABLE'
  IF 0 rows: ROLLBACK; RETURN 409

  v_price <- Q1 的 CurrentPrice

  INSERT INTO purchase_order (listing_id, buyer_email, status, final_price_cents)
  VALUES (:listing_id, :buyer_email, 'PENDING', v_price)
COMMIT
RETURN 新订单的 id
```

- 事务到这里就提交。后面的验车、付款、过户都在事务**外面**调用。
- 车不存在时也是改到 0 行，要返回 404 的话先用 Q1 查一次。

### T2 完成交易

过户成功后执行。两处修改要么都成功，要么都不做。

```sql
PROCEDURE CompleteOrder(:order_id, :listing_id)
BEGIN TRANSACTION
  UPDATE listing SET status = 'SOLD'
  WHERE id = :listing_id AND status = 'RESERVED'
  IF 0 rows: ROLLBACK; RETURN 'listing not reserved'

  UPDATE purchase_order SET status = 'COMPLETED', completed_at = now()
  WHERE id = :order_id AND status = 'PENDING'
  IF 0 rows: ROLLBACK; RETURN 'order not pending'
COMMIT
```

- 所有事务都先改 `listing`，再改 `purchase_order`。顺序一致，就不会互相等成死锁。
