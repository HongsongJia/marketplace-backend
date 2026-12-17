CREATE TABLE seller (
  id     BIGINT PRIMARY KEY GENERATED ALWAYS AS IDENTITY,  -- 卖家编号，自动生成，不能手动指定
  name   TEXT   NOT NULL,                                  -- 卖家名称
  weight INT    NOT NULL DEFAULT 1,                        -- 公平排队的权重，阶段 5 用

  CONSTRAINT ck_seller_weight CHECK (weight > 0)  -- 权重必须大于 0
);


CREATE TABLE listing (
  id        BIGINT      PRIMARY KEY GENERATED ALWAYS AS IDENTITY,  -- 车辆编号，自动生成
  seller_id BIGINT      NOT NULL,                                  -- 所属卖家
  title     TEXT        NOT NULL,                                  -- 标题，比如 2019 Civic
  status    TEXT        NOT NULL DEFAULT 'AVAILABLE',              -- 状态：在售 / 已锁定 / 已售出 / 已撤回
  posted_at TIMESTAMPTZ NOT NULL DEFAULT now(),                    -- 上架时间

  CONSTRAINT fk_listing_seller_id FOREIGN KEY (seller_id) REFERENCES seller(id),                    -- 卖家必须存在
  CONSTRAINT ck_listing_status    CHECK (status IN ('AVAILABLE', 'RESERVED', 'SOLD', 'WITHDRAWN'))  -- 状态只能是这四个值
);

CREATE INDEX index_listing_seller ON listing (seller_id, posted_at);  -- 卖家报表按卖家和上架时间查，也给外键 seller_id 补上索引


CREATE TABLE price_history (
  listing_id   BIGINT,           -- 哪辆车
  effective_at TIMESTAMPTZ,      -- 价格生效时间；改价就加一行，不改旧行
  price_cents  BIGINT NOT NULL,  -- 价格，单位是分

  CONSTRAINT pk_price_history             PRIMARY KEY (listing_id, effective_at),           -- 同一辆车同一时刻只有一个价格
  CONSTRAINT fk_price_history_listing_id  FOREIGN KEY (listing_id) REFERENCES listing(id),  -- 车必须存在
  CONSTRAINT ck_price_history_price_cents CHECK (price_cents > 0)                           -- 价格必须大于 0
);


CREATE TABLE purchase_order (
  id                BIGINT      PRIMARY KEY GENERATED ALWAYS AS IDENTITY,  -- 订单编号，自动生成
  listing_id        BIGINT      NOT NULL,                                  -- 买的哪辆车
  buyer_email       TEXT        NOT NULL,                                  -- 买家邮箱
  status            TEXT        NOT NULL DEFAULT 'PENDING',                -- 状态：处理中 / 已完成 / 已取消
  final_price_cents BIGINT      NOT NULL,                                  -- 成交价（分），下单时定下，之后车再降价也不变
  idempotency_key   TEXT,                                                  -- 幂等键：重试时带同一个 key 就不会下两单，可以为空
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),                    -- 下单时间
  completed_at      TIMESTAMPTZ,                                           -- 完成时间，没完成时为空

  CONSTRAINT fk_purchase_order_listing_id        FOREIGN KEY (listing_id) REFERENCES listing(id),             -- 车必须存在
  CONSTRAINT uq_purchase_order_idempotency_key   UNIQUE (idempotency_key),                                    -- 同一个幂等键只能用一次
  CONSTRAINT ck_purchase_order_status            CHECK (status IN ('PENDING', 'COMPLETED', 'CANCELLED')),     -- 状态只能是这三个值
  CONSTRAINT ck_purchase_order_final_price_cents CHECK (final_price_cents > 0),                               -- 成交价必须大于 0
  CONSTRAINT ck_purchase_order_completed_at      CHECK ((status = 'COMPLETED') = (completed_at IS NOT NULL))  -- 已完成就必须有完成时间，没完成就必须没有
);

CREATE UNIQUE INDEX uq_purchase_order_active_listing ON purchase_order (listing_id) WHERE status IN ('PENDING', 'COMPLETED');  -- 同一辆车最多一张有效订单，取消的不算，车还能再卖
