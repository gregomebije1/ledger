-- ============================================================================
-- 1. BASE LAYER ENUMS & EXTENSIONS
-- ============================================================================
-- installs and enables the uuid-ossp extension - Universally Unique Identifiers
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- Restricts account behaviors based on traditional accounting classifications
CREATE TYPE account_type AS ENUM ('ASSET', 'LIABILITY', 'EQUITY', 'REVENUE', 'EXPENSE');
-- \dT+ account_type

-- ============================================================================
-- 2. ORGANISATIONAL LAYER TABLES (TENANTS & USERS)
-- ============================================================================

-- Tenants Table: Represents the core isolated billing/business boundaries
CREATE TABLE tenants (
    id VARCHAR(64) PRIMARY KEY, -- String ID matching your app identifiers (e.g. 'tenant-a')
    name VARCHAR(255) NOT NULL,
    plan_tier VARCHAR(32) NOT NULL DEFAULT 'FREE',
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Users Table: Explicit individual human actors
CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    email VARCHAR(255) NOT NULL,
    password_hash VARCHAR(255) NOT NULL, -- Managed safely by your security framework
    first_name VARCHAR(128) NOT NULL,
    last_name VARCHAR(128) NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- Emails must be unique WITHIN their respective company boundaries
    CONSTRAINT uq_users_email UNIQUE (email)
);

CREATE TABLE users_tenants (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_id UUID NOT NULL REFERENCES users(id)  ON DELETE RESTRICT,
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, 
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, 
    
    CONSTRAINT uq_users_tenants UNIQUE (user_id, tenant_id)
);
-- ============================================================================
-- 3. CORE FINANCIAL LEDGER SCHEMAS AND TABLES
-- ============================================================================

-- Accounts Table : Defines the Chart of Accounts (COA)
CREATE TABLE accounts (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    account_code VARCHAR(64),
    name VARCHAR(255) NOT NULL,
    type account_type NOT NULL,
    currency VARCHAR(3) NOT NULL, -- ISO 4217 Currency Code (e.g., 'GBP')
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT uq_accounts_tenant_id UNIQUE (tenant_id, id)
);

-- Ledger Transactions Table - The immutable header block
CREATE TABLE ledger_transactions (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    memo VARCHAR(512) NOT NULL,
    posted_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- IDEMPOTENCY GUARD: Prevents duplicate processing from creating multiple entries
    idempotency_key VARCHAR(255) NOT NULL,
    reversal_of UUID REFERENCES ledger_transactions(id),
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT uq_transactions_tenant_idempotency UNIQUE (tenant_id, idempotency_key)
);

-- Ledger Entries Table:  The transactional lines (Splits)
-- integer columns (minor units, e.g. cents). Each line is EITHER a debit amount OR a
-- credit amount, never both and never zero.
CREATE TABLE ledger_entries (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    transaction_id UUID NOT NULL REFERENCES ledger_transactions(id) ON DELETE RESTRICT,
    account_id UUID NOT NULL REFERENCES accounts(id) ON DELETE RESTRICT,

    sub_ref VARCHAR(64),       -- wallet id or merchant id
    -- MINOR UNITS REQUIREMENT: Stored as a signed integer (cents/pence). 
    -- Zero value is strictly rejected.
    debit  BIGINT NOT NULL DEFAULT 0 CHECK (debit  >= 0),
    credit BIGINT NOT NULL DEFAULT 0 CHECK (credit >= 0),
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT ck_entry_one_side CHECK (
        (debit > 0 AND credit = 0) OR (debit = 0 AND credit > 0)
    )
);


-- ============================================================================
-- 4. PRODUCTION-GRADE PERFORMANCE INDEXING
-- ============================================================================

-- Isolate user lookups by tenant context
CREATE INDEX idx_users_tenant_lookup ON users_tenants (user_id, tenant_id);

-- Leading with sub_ref to isolate financial statement compilation instantly
CREATE INDEX idx_ledger_entries_tenant_account_date
ON ledger_entries (account_id, sub_ref, created_at DESC);

-- Speeds up transaction history inspections while respecting isolation
CREATE INDEX idx_ledger_entries_tenant_transaction_id
ON ledger_entries (transaction_id, sub_ref);

-- ============================================================================
-- 5. INTEGRITY RULES & TRIGGER DEPENDENCIES (TENANT AWARE)
-- ============================================================================
/**
 * CONSTRAINT RULE: Zero-Sum Balancing Guarantee
 * This deferred trigger verifies that the sum of all entry amounts inside a
 * transaction equals EXACTLY zero before the transaction is permanently committed.
 */
-- Entries carry no currency of their own, so it is taken from the account.
-- (Joined on account id only: tenant/account consistency is a foreign-key
-- concern and is deliberately not hidden inside this check.)
CREATE OR REPLACE FUNCTION verify_ledger_transaction_balances()
RETURNS TRIGGER AS $$
DECLARE
    v_entry_count INT;
    v_currency    TEXT;
    v_debits      BIGINT;
    v_credits     BIGINT;
BEGIN
    -- Sum up the lines for the target transaction ID
    SELECT COUNT(*)
    INTO v_entry_count
    FROM ledger_entries
    WHERE transaction_id = NEW.transaction_id
      AND tenant_id = NEW.tenant_id;

     -- Financial Validation 1: A transaction cannot be empty
    IF v_entry_count < 2 THEN
        RAISE EXCEPTION 'Ledger transaction % (Tenant: %) must contain at least 2 entries for double-entry bookkeeping.',
            NEW.transaction_id, NEW.tenant_id;
    END IF;

    SELECT a.currency, SUM(e.debit), SUM(e.credit)
    INTO v_currency, v_debits, v_credits
    FROM ledger_entries e
    JOIN accounts a ON a.id = e.account_id
    WHERE e.transaction_id = NEW.transaction_id
      AND e.tenant_id = NEW.tenant_id
    GROUP BY a.currency
    HAVING SUM(e.debit) <> SUM(e.credit)
    LIMIT 1;

    -- Financial Validation 2: Sum of Debits (+) and Credits (-) must cancel out to 0
    IF FOUND THEN
        RAISE EXCEPTION 'Ledger transaction % (Tenant: %) is unbalanced in currency %: debits % <> credits % minor units.',
            NEW.transaction_id, NEW.tenant_id, v_currency, v_debits, v_credits;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Apply the balancing constraint trigger across the transaction lifecycle
CREATE CONSTRAINT TRIGGER trg_enforce_double_entry_balance
AFTER INSERT OR UPDATE OR DELETE ON ledger_entries
DEFERRABLE INITIALLY DEFERRED -- Runs at the very end of the transaction commit block
FOR EACH ROW
EXECUTE FUNCTION verify_ledger_transaction_balances();

-- Immutability Protection Block
/**
 * CONSTRAIN RULE: Absolute Immutability Block
 * Financial compliance frameworks state that historical ledger data cannot be updated or deleted.
 * Errors are resolved by posting a new, reversing balancing transaction.
 */
CREATE OR REPLACE FUNCTION protect_ledger_immutability()
RETURNS TRIGGER AS $$
BEGIN
    RAISE EXCEPTION 'Immutability Violation: Changing or deleting historical ledger lines is strictly forbidden.';
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_immutable_entries BEFORE UPDATE OR DELETE ON ledger_entries FOR EACH ROW EXECUTE FUNCTION protect_ledger_immutability();
CREATE TRIGGER trg_immutable_transactions BEFORE UPDATE OR DELETE ON ledger_transactions FOR EACH ROW EXECUTE FUNCTION protect_ledger_immutability();


/*Calculating real-time account balances by scanning millions of rows using 
SUM(debit) or SUM(credit) will quickly degrade database performance as your transaction 
history grows.To solve this, use an asynchronously refreshed Materialized View acting 
as a high-performance cache layer, combined with a Snapshot Delta pattern 
to calculate real-time values instantly.
*/
-- ============================================================================
-- 6. MATERIALIZED VIEW CACHE LAYER (TENANT AGGREGATED) - PERFORMANCE BOOSTS
-- snapshot_balance is DEBIT-POSITIVE (right for ASSET/EXPENSE accounts).
-- For LIABILITY/EQUITY/REVENUE the "natural" balance is credits - debits,
-- i.e. -snapshot_balance; derive that from accounts.type when presenting.
CREATE MATERIALIZED VIEW mv_account_balances AS
SELECT
    tenant_id,
    account_id,
    SUM(debit)  AS total_debits,
    SUM(credit) AS total_credits,
    SUM(debit) - SUM(credit) AS snapshot_balance,
    MAX(created_at) AS last_calculated_at
FROM ledger_entries
GROUP BY tenant_id, account_id;

-- UNIQUE index is MANDATORY to allow "REFRESH MATERIALIZED VIEW CONCURRENTLY"
-- This prevents the view from locking out read requests while updating!
CREATE UNIQUE INDEX idx_mv_balances_tenant_account ON mv_account_balances (tenant_id, account_id);

-- Composite covering index to allow rapid balance extractions
-- CREATE INDEX idx_mv_balances_lookup ON mv_account_balances (account_id, snapshot_balance);
-- REFRESH MATERIALIZED VIEW CONCURRENTLY mv_account_balances;



-- ############################################################################
-- Reusable "look at the ledger" query: run it after any step.
-- ############################################################################
-- ============================================================================
-- MATERIALIZED VIEW OF LEDGER ENTRIES
CREATE MATERIALIZED VIEW mv_ledger_entries AS
SELECT
    t.tenant_id, 
    t.idempotency_key,
    a.name AS account, 
    a.currency, 
    e.debit, 
    e.credit
FROM ledger_entries e
JOIN ledger_transactions t ON t.id = e.transaction_id
JOIN accounts a            ON a.id = e.account_id
ORDER BY t.created_at, t.idempotency_key, e.debit DESC;

CREATE UNIQUE INDEX idx_mv_ledger_entries  ON mv_ledger_entries  (tenant_id, idempotency_key, account);

REFRESH MATERIALIZED VIEW CONCURRENTLY mv_ledger_entries ;
SELECT * FROM mv_ledger_entries;


-- ============================================================================
-- MATERIALIZED VIEW OF TRIAL BALANCE
-- ...and a balance query. "balance" is the account's NATURAL balance:
--   ASSET/EXPENSE   = debits - credits
--   everything else = credits - debits      (so Equity shows POSITIVE after funding)
CREATE MATERIALIZED VIEW mv_trial_balance AS 
SELECT a.tenant_id, a.name, a.type, a.currency,
       COALESCE(SUM(e.debit), 0)  AS debits,
       COALESCE(SUM(e.credit), 0) AS credits,
       CASE WHEN a.type IN ('ASSET', 'EXPENSE')
            THEN COALESCE(SUM(e.debit), 0)  - COALESCE(SUM(e.credit), 0)
            ELSE COALESCE(SUM(e.credit), 0) - COALESCE(SUM(e.debit), 0)
       END AS balance
FROM accounts a
LEFT JOIN ledger_entries e ON e.account_id = a.id
GROUP BY a.id
ORDER BY a.tenant_id, a.name;

CREATE UNIQUE INDEX idx_mv_trial_balance  ON mv_trial_balance  (tenant_id, name);

REFRESH MATERIALIZED VIEW CONCURRENTLY mv_trial_balance ;
SELECT * FROM mv_trial_balance;


/*
account_balance_projection
Ran after every insert 
*/
CREATE TABLE account_balance_projection (
    tenant_id    VARCHAR(64) NOT NULL REFERENCES tenants(id),
    account_id   UUID        NOT NULL REFERENCES accounts(id),
    total_debits  BIGINT     NOT NULL DEFAULT 0,
    total_credits BIGINT     NOT NULL DEFAULT 0,
    updated_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    PRIMARY KEY (tenant_id, account_id)
);

CREATE OR REPLACE FUNCTION apply_entry_to_projection() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    INSERT INTO account_balance_projection (tenant_id, account_id, total_debits, total_credits)
    VALUES (NEW.tenant_id, NEW.account_id, NEW.debit, NEW.credit)
    ON CONFLICT (tenant_id, account_id) DO UPDATE
       SET total_debits  = account_balance_projection.total_debits  + EXCLUDED.total_debits,
           total_credits = account_balance_projection.total_credits + EXCLUDED.total_credits,
           updated_at    = now();
    RETURN NULL;
END $$;

CREATE TRIGGER trg_project_entry
AFTER INSERT ON ledger_entries
FOR EACH ROW EXECUTE FUNCTION apply_entry_to_projection();




CREATE OR REPLACE FUNCTION fn_reverse(
    p_tenant_id         VARCHAR(64),
   -- p_account_id        UUID,
    p_idem_key          VARCHAR(64),
    p_original_idem_key VARCHAR(64),
    p_memo              TEXT DEFAULT NULL
)
RETURNS TEXT
LANGUAGE plpgsql AS $$
DECLARE
    v_orig_id     UUID;
    v_orig_memo   TEXT;
    v_orig_rev_of UUID;
    v_new_tx_id   UUID;
    v_line_count  INT;
BEGIN
    SELECT e.id, e.memo, e.reversal_of
      INTO v_orig_id, v_orig_memo, v_orig_rev_of
      FROM ledger_transactions e
     WHERE e.tenant_id = p_tenant_id
       AND e.idempotency_key = p_original_idem_key
       AND EXISTS (
           SELECT 1
             FROM ledger_entries le
            WHERE le.tenant_id = e.tenant_id
              AND le.transaction_id = e.id
              --AND le.account_id = p_account_id
       );

    IF NOT FOUND THEN
        RETURN 'not_found';
    END IF;

    IF v_orig_rev_of IS NOT NULL THEN
        RETURN 'cannot_reverse_reversal';
    END IF;

    INSERT INTO ledger_transactions (tenant_id, memo, idempotency_key, reversal_of)
    VALUES (
        p_tenant_id,
        COALESCE(NULLIF(btrim(p_memo), ''), 'Reversal of ' || COALESCE(v_orig_memo, '')),
        p_idem_key,
        v_orig_id
    )
    ON CONFLICT DO NOTHING
    RETURNING id INTO v_new_tx_id;

    IF v_new_tx_id IS NULL THEN
        RETURN 'already_reversed';
    END IF;

    INSERT INTO ledger_entries (tenant_id, transaction_id, account_id, sub_ref, debit, credit)
    SELECT l.tenant_id, v_new_tx_id, l.account_id, l.sub_ref, l.credit, l.debit
      FROM ledger_entries l
     WHERE l.tenant_id = p_tenant_id
       AND l.transaction_id = v_orig_id;

    GET DIAGNOSTICS v_line_count = ROW_COUNT;
    IF v_line_count = 0 THEN
        RAISE EXCEPTION 'Original transaction % has no ledger entries', v_orig_id;
    END IF;

    RETURN 'posted';
END;
$$;



CREATE OR REPLACE FUNCTION fn_get_transaction(
    p_tenant_id VARCHAR(64),
    p_entry_id  VARCHAR(255)
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    tx            ledger_transactions%ROWTYPE;
    v_seq         BIGINT;
    v_reversal_of VARCHAR(255);
    v_lines       JSONB;
BEGIN
    -- 1. Fetch the transaction header
    SELECT *
      INTO tx
      FROM ledger_transactions
     WHERE tenant_id = p_tenant_id
       AND idempotency_key = p_entry_id;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    -- 2. Compute its sequence number within the tenant
    SELECT COUNT(*)
      INTO v_seq
      FROM ledger_transactions
     WHERE tenant_id = p_tenant_id
       AND (posted_at, created_at, id) <= (tx.posted_at, tx.created_at, tx.id);

    -- 3. Look up the original entry_id if this is a reversal
    IF tx.reversal_of IS NOT NULL THEN
        SELECT idempotency_key
          INTO v_reversal_of
          FROM ledger_transactions
         WHERE tenant_id = p_tenant_id
           AND id = tx.reversal_of;
    END IF;

    -- 4. Build the entry lines array
    SELECT COALESCE(jsonb_agg(line ORDER BY le.created_at, le.id), '[]'::jsonb)
      INTO v_lines
      FROM ledger_entries le
      JOIN accounts a
        ON a.id = le.account_id
       AND a.tenant_id = le.tenant_id
     CROSS JOIN LATERAL (
         SELECT jsonb_strip_nulls(
             jsonb_build_object(
                 'account', a.account_code,
                 'sub_ref', le.sub_ref,
                 'debit',   NULLIF(le.debit, 0),
                 'credit',  NULLIF(le.credit, 0)
             )
         ) AS line
     ) item
     WHERE le.tenant_id = p_tenant_id
       AND le.transaction_id = tx.id;

    -- 5. Assemble final JSON response
    RETURN jsonb_build_object(
        'entry_id',    tx.idempotency_key,
        'memo',        tx.memo,
        'seq',         v_seq,
        'posted_at',   to_char(tx.posted_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'reversal_of', v_reversal_of,
        'lines',       v_lines
    );
END;
$$;

--select * from fn_get_transaction('string', 'f0000000-0000-0000-0000-000000000001');
/*
SELECT * FROM fn_reverse(
    'string',
    'f0000000-0000-0000-0000-00000000000c',
    'f0000000-0000-0000-0000-000000000001',
    'bank rejected the withdrawal');
*/
CREATE OR REPLACE FUNCTION fn_get_balance(
    p_tenant_id  VARCHAR(64),
    p_account_id VARCHAR(64),
    p_sub_ref    VARCHAR(64) DEFAULT NULL,
    p_as_of      TIMESTAMPTZ DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
STABLE
AS $$
DECLARE
    v_account_code VARCHAR(64);
    v_normal_side  TEXT;
    v_as_of_seq    BIGINT;
    v_balance      BIGINT;
BEGIN
    -- 1. Resolve account_code and normal side by (tenant_id, id)
    SELECT account_code,
           CASE
               WHEN type IN ('ASSET', 'EXPENSE') THEN 'debit'
               ELSE 'credit'
           END
      INTO v_account_code, v_normal_side
      FROM accounts
     WHERE tenant_id = p_tenant_id
       AND id = p_account_id::uuid;

    IF NOT FOUND THEN
        RETURN NULL;
    END IF;

    -- 2. Find latest sequence number for the tenant up to p_as_of
    SELECT COUNT(*)
      INTO v_as_of_seq
      FROM ledger_transactions
     WHERE tenant_id = p_tenant_id
       AND (p_as_of IS NULL OR posted_at <= p_as_of);

    -- 3. Sum entries on the account's normal side up to p_as_of
    SELECT COALESCE(SUM(
               CASE
                   WHEN v_normal_side = 'debit' THEN le.debit - le.credit
                   ELSE le.credit - le.debit
               END
           ), 0)
      INTO v_balance
      FROM ledger_entries le
      JOIN ledger_transactions lt
        ON lt.id = le.transaction_id
       AND lt.tenant_id = le.tenant_id
     WHERE le.tenant_id = p_tenant_id
       AND le.account_id = p_account_id::uuid
       AND (p_sub_ref IS NULL OR le.sub_ref = p_sub_ref)
       AND (p_as_of IS NULL OR lt.posted_at <= p_as_of);

    -- 4. Return exact JSON shape (omits sub_ref when NULL)
    RETURN jsonb_strip_nulls(
        jsonb_build_object(
            'book',          p_tenant_id,
            'account',       COALESCE(v_account_code, p_account_id::text),
            'sub_ref',       p_sub_ref,
            'balance',       v_balance,
            'normal_side',   v_normal_side,
            'as_of_seq',     v_as_of_seq,
            'computed_from', 'ledger'
        )
    );
END;
$$;

CREATE OR REPLACE FUNCTION fn_get_accounts(
    p_tenant_id VARCHAR(64),
    p_type      account_type DEFAULT NULL,
    p_is_active BOOLEAN DEFAULT NULL
)
RETURNS JSONB
LANGUAGE sql
STABLE
AS $$
    SELECT COALESCE(
        jsonb_agg(
            jsonb_build_object(
                'id',           a.id,
                'tenant_id',    a.tenant_id,
                'account_code', a.account_code,
                'name',         a.name,
                'type',         a.type,
                'currency',     a.currency,
                'is_active',    a.is_active,
                'normal_side',  CASE
                                    WHEN a.type IN ('ASSET', 'EXPENSE') THEN 'debit'
                                    ELSE 'credit'
                                END,
                'created_at',   to_char(a.created_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
                'updated_at',   to_char(a.updated_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"')
            )
            ORDER BY a.account_code NULLS LAST, a.name
        ),
        '[]'::jsonb
    )
    FROM accounts a
    WHERE a.tenant_id = p_tenant_id
      AND (p_type IS NULL OR a.type = p_type)
      AND (p_is_active IS NULL OR a.is_active = p_is_active);
$$;


/*
SELECT tenant_id, account_id, SUM(debit), SUM(credit) FROM ledger_entries GROUP BY 1,2

SELECT p.* FROM account_balance_projection p 
JOIN 
(SELECT account_id, SUM(debit) d, SUM(credit) c FROM ledger_entries GROUP BY 1) 
 l USING (account_id) WHERE p.total_debits <> l.d OR p.total_credits <> l.c;
*/


/**

The Production "Real-Time Balance" Hybrid Query
While a materialized view is fast, it only reflects data up to the moment it was last refreshed. 
If a payment was made 1 second ago, a stale view won't see it.
To achieve sub-millisecond real-time accuracy, the query below reads the fast snapshot balance 
and adds any new delta entries written after the snapshot timestamp. 
This allows you to inspect millions of historical lines instantly 
while maintaining real-time accuracy down to the millisecond

CREATE OR REPLACE FUNCTION get_real_time_balance(p_account_id UUID)
RETURNS BIGINT AS $$
DECLARE
    v_snapshot_balance BIGINT;
    v_last_snapshot_time TIMESTAMP WITH TIME ZONE;
    v_delta_balance BIGINT;
BEGIN
    -- 1. Grab the cached snapshot values
    SELECT snapshot_balance, last_entry_at
    INTO v_snapshot_balance, v_last_snapshot_time
    FROM mv_account_balances
    WHERE account_id = p_account_id;

    -- Handle case where account hasn't been snapshotted yet
    IF NOT FOUND THEN
        v_snapshot_balance := 0;
        v_last_snapshot_time := '1970-01-01 00:00:00+00'::TIMESTAMPTZ;
    END IF;

    -- 2. Calculate only the tiny delta since the last snapshot time (Extremely Fast)
    SELECT COALESCE(SUM(amount), 0)
    INTO v_delta_balance
    FROM ledger_entries
    WHERE account_id = p_account_id
      AND created_at > v_last_snapshot_time;

    -- 3. Return the absolute up-to-the-millisecond balance
    RETURN v_snapshot_balance + v_delta_balance;
END;
$$ LANGUAGE plpgsql STABLE;


Automated Refresh Orchestration
To keep the materialized view background cache fresh without slowing down your active web requests, 
you can refresh it concurrently. This means the view updates in the background without locking your
 tables or blocking user API reads.
How to Refresh Concurrently (SQL Command)Run this command periodically 
via a background worker or cron utility (e.g., every 5 to 15 minutes):
REFRESH MATERIALIZED VIEW CONCURRENTLY mv_account_balances;

Automated Database-Level Trigger (Optional alternative for lower volume)
If your ledger does not process hundreds of transactions per second, 
you can automate updates using a database trigger rule that refreshes 
every N transactions

CREATE OR REPLACE FUNCTION schedule_ledger_refresh()
RETURNS TRIGGER AS $$
BEGIN
    -- For production high-volume, I will call this via pg_cron or Spring Boot @Scheduled instead
    -- to avoid adding overhead to the core transaction path.
    REFRESH MATERIALIZED VIEW CONCURRENTLY mv_account_balances;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_refresh_balances_layer
AFTER INSERT ON ledger_entries
REFERENCING NEW TABLE AS new_entries
FOR EACH STATEMENT
EXECUTE FUNCTION schedule_ledger_refresh();
*/


--=====================
/*
CREATE TABLE books (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(), 
    name TEXT UNIQUE NOT NULL);

CREATE TABLE accounts (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    book_id UUID NOT NULL REFERENCES books(id), 
    code TEXT NOT NULL,
    name TEXT NOT NULL, 
    type TEXT NOT NULL, 
    UNIQUE (book_id, code));

CREATE TABLE journal_entries (
    id UUID PRIMARY KEY,      -- caller-supplied = idempotency key
    book_id UUID NOT NULL REFERENCES books(id), 
    memo TEXT,
    posted_at TIMESTAMPTZ NOT NULL DEFAULT now());

CREATE TABLE journal_lines (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    entry_id UUID NOT NULL REFERENCES journal_entries(id),
    account_id UUID NOT NULL REFERENCES accounts(id),
    sub_ref UUID,                                         -- wallet id or merchant id
    debit BIGINT NOT NULL DEFAULT 0, 
    credit BIGINT NOT NULL DEFAULT 0,
    CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0)));
CREATE INDEX ON journal_lines (account_id, sub_ref);

INSERT INTO books (name) VALUES ('wallet'), ('gateway');
INSERT INTO accounts (book_id, code, name, type)
SELECT b.id, v.code, v.name, v.type FROM (VALUES
 ('wallet','W010','Settlement Bank','Asset'), ('wallet','W100','Customer Available','Liability'),
 ('wallet','W110','Customer Held','Liability'), ('wallet','W200','Fee Revenue','Revenue'),
 ('wallet','W210','Gateway Fees Expense','Expense'), ('wallet','W300','Funding Receivable','Asset'),
 ('wallet','W400','Vendor Payout Clearing','Asset'),
 ('gateway','G100','Processor Receivable','Asset'), ('gateway','G110','Gateway Bank','Asset'),
 ('gateway','G200','Merchant Settlement Payable','Liability'),
 ('gateway','G300','Processing Fee Revenue','Revenue'), ('gateway','G400','Interchange Expense','Expense')
) AS v(book,code,name,type) JOIN books b ON b.name = v.book;


-- [Ledger DB]  (:'x' = value bound from the request body)
-- POST /ledger/v1/entries, with body {entry_id, book, memo, lines:[{account, sub_ref, debit, credit}]}
DROP FUNCTION IF EXISTS post_journal_entry;
CREATE OR REPLACE FUNCTION post_journal_entry(
  p_entry_id uuid,
  p_book     text,
  p_memo     text,
  p_lines    jsonb   -- [{"account": "1000", "sub_ref": null, "debit": 100, "credit": 0}, ...]
) RETURNS jsonb
LANGUAGE plpgsql
AS $$
DECLARE
  v_book_id   uuid;
  v_new_id    uuid;
  v_expected  int;
  v_inserted  int;
  v_status    text;
  v_result    jsonb;
BEGIN
  IF p_lines IS NULL OR jsonb_typeof(p_lines) <> 'array'
     OR jsonb_array_length(p_lines) = 0 THEN
    RAISE EXCEPTION 'lines must be a non-empty JSON array'
      USING ERRCODE = 'PE422';
  END IF;
  v_expected := jsonb_array_length(p_lines);

  -- Distinguish "no such book" from "replay" (your original SQL conflates them)
  SELECT id INTO v_book_id FROM books WHERE name = p_book;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'unknown book: %', p_book USING ERRCODE = 'PE404';
  END IF;

  INSERT INTO journal_entries (id, book_id, memo)
  VALUES (p_entry_id, v_book_id, p_memo)
  ON CONFLICT (id) DO NOTHING
  RETURNING id INTO v_new_id;

  IF v_new_id IS NULL THEN
    -- Replay of a finished call: write nothing, return the original result
    v_status := 'replayed';
  ELSE
    v_status := 'created';

    INSERT INTO journal_lines (entry_id, account_id, sub_ref, debit, credit)
    SELECT v_new_id, a.id, l.sub_ref, COALESCE(l.debit, 0), COALESCE(l.credit, 0)
    FROM jsonb_to_recordset(p_lines)
         AS l(account text, sub_ref uuid, debit bigint, credit bigint)
    JOIN accounts a ON a.book_id = v_book_id AND a.code = l.account;

    GET DIAGNOSTICS v_inserted = ROW_COUNT;

    -- Raising rolls back the entry insert above (and the caller's transaction/savepoint)
    IF v_inserted <> v_expected THEN
      RAISE EXCEPTION 'unknown account in lines (% of % matched)', v_inserted, v_expected
        USING ERRCODE = 'PE422';
    END IF;
  END IF;

  -- Build the result from what's actually stored, so replays return the original
  SELECT jsonb_build_object(
           'status',   v_status,
           'entry_id', e.id,
           'book',     p_book,
           'memo',     e.memo,
           'lines',    COALESCE(jsonb_agg(jsonb_build_object(
                          'account', a.code,
                          'sub_ref', jl.sub_ref,
                          'debit',   jl.debit,
                          'credit',  jl.credit) ORDER BY a.code), '[]'::jsonb))
  INTO v_result
  FROM journal_entries e
  LEFT JOIN journal_lines jl ON jl.entry_id = e.id
  LEFT JOIN accounts a       ON a.id = jl.account_id
  WHERE e.id = p_entry_id
  GROUP BY e.id, e.memo;

  RETURN v_result;
END;
$$;

/*
    SELECT post_journal_entry(
    '7b0f3c52-9a1e-4c55-8d3a-0f6a2b9e1d11'::uuid,
    'wallet',
    'Invoice #1042',
    '[
        {"account": "W400", "sub_ref": "c1a2b3d4-1111-4222-8333-444455556666","debit": 12000},
        {"account": "W100",  "sub_ref": null, "credit": 12000}
    ]'::jsonb
    );
*/


SELECT b.name AS book, a.code, l.sub_ref, l.debit, l.credit
FROM journal_lines l JOIN accounts a ON a.id = l.account_id JOIN books b ON b.id = a.book_id
WHERE l.entry_id IN (:e1, :e3) ORDER BY b.name, a.code;
*/