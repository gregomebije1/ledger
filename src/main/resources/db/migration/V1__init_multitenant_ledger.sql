-- installs and enables the uuid-ossp extension - Universally Unique Identifiers
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

CREATE TYPE account_type AS ENUM ('ASSET', 'LIABILITY', 'EQUITY', 'REVENUE', 'EXPENSE');


-- ============================================================================
-- CORE TABLES
-- ============================================================================

-- Represents the core isolated business boundaries
CREATE TABLE tenants (
    id VARCHAR(64) PRIMARY KEY, -- (e.g. 'tenant-a')
    name VARCHAR(255) NOT NULL,
    plan_tier VARCHAR(32) NOT NULL DEFAULT 'FREE',
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP
);

-- Different users exist such as an external accountants, the founder, an employee all belonging 
-- to the same Tenant organization.
CREATE TABLE users (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    email VARCHAR(255) NOT NULL,
    password_hash VARCHAR(255) NOT NULL, -- Managed safely by SpringBoot 
    first_name VARCHAR(128) NOT NULL,
    last_name VARCHAR(128) NOT NULL,
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- Emails must be unique WITHIN their respective company boundaries
    CONSTRAINT uq_users_email UNIQUE (email)
);

-- Tie users and tenants together.
CREATE TABLE users_tenants (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_id UUID NOT NULL REFERENCES users(id)  ON DELETE RESTRICT,
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, 
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP, 
    
    CONSTRAINT uq_users_tenants UNIQUE (user_id, tenant_id)
);

-- Our Chart of accounts
CREATE TABLE accounts (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    account_code VARCHAR(64),
    name VARCHAR(255) NOT NULL,
    type account_type NOT NULL, 
    currency VARCHAR(3) NOT NULL, -- ISO 4217 Currency Code (e.g., 'GBP' or 'USD')
    is_active BOOLEAN NOT NULL DEFAULT TRUE,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- tie accounts to tenants
    CONSTRAINT uq_accounts_tenant_id UNIQUE (tenant_id, id)
);

CREATE TABLE ledger_transactions (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    memo VARCHAR(512) NOT NULL,
    posted_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,
    idempotency_key VARCHAR(255) NOT NULL, -- no multiple entries
    reversal_of UUID,
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    CONSTRAINT uq_transactions_tenant_idempotency UNIQUE (tenant_id, idempotency_key),
    CONSTRAINT uq_transactions_tenant_id UNIQUE (tenant_id, id),

    -- Stops a second reversal
    CONSTRAINT uq_one_reversal UNIQUE (reversal_of),

    -- a reversal must belong to the same tenant as the original
    CONSTRAINT fk_reversal_tenant FOREIGN KEY (tenant_id, reversal_of)
        REFERENCES ledger_transactions (tenant_id, id)
);


CREATE TABLE ledger_entries (
    id UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    tenant_id VARCHAR(64) NOT NULL REFERENCES tenants(id) ON DELETE RESTRICT,
    transaction_id UUID NOT NULL,
    account_id UUID NOT NULL,

    -- A line may carry a sub_ref: the customer wallet Id or merchant id
    -- That gives per-customer balances inside one account (a sub-ledger) 
    -- without creating an account per customer.
    sub_ref VARCHAR(64), 

    -- Minor units requirement: Stored as a signed integer (cents/pence). 
    -- Zero value is strictly rejected.
    debit  BIGINT NOT NULL DEFAULT 0 CHECK (debit  >= 0),
    credit BIGINT NOT NULL DEFAULT 0 CHECK (credit >= 0),
    created_at TIMESTAMP WITH TIME ZONE NOT NULL DEFAULT CURRENT_TIMESTAMP,

    -- every row must be strictly a debit OR strictly a credit—never both, 
    -- never zero, and never negative.
    CONSTRAINT ck_entry_one_side CHECK (
        (debit > 0 AND credit = 0) OR (debit = 0 AND credit > 0)
    ),
    -- A ledger entry must belong to only one tenant/transaction
    -- Can't commit a header(header) without lines (entries)
    CONSTRAINT fk_entry_tx_tenant FOREIGN KEY (tenant_id, transaction_id)
        REFERENCES ledger_transactions (tenant_id, id) ON DELETE RESTRICT,

    -- A ledger entry must belong to an account which must also belong to a tenant
    CONSTRAINT fk_entry_account_tenant FOREIGN KEY (tenant_id, account_id)
        REFERENCES accounts (tenant_id, id) ON DELETE RESTRICT
);


-- ============================================================================
-- INDEXING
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
-- INTEGRITY RULES & TRIGGER DEPENDENCIES (TENANT AWARE)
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
SUM(debit) or SUM(credit) will quickly degrade database performance as the transaction 
history grows.To solve this, we use an asynchronously refreshed materialized View acting 
as a high-performance cache layer, combined with a snapshot delta pattern 
to calculate real-time values instantly.
*/
-- ============================================================================
-- MATERIALIZED VIEW CACHE LAYER (TENANT AGGREGATED) - PERFORMANCE BOOSTS
-- snapshot_balance is DEBIT-POSITIVE (right for ASSET/EXPENSE accounts).
-- For LIABILITY/EQUITY/REVENUE the "natural" balance is credits - debits,
-- i.e. -snapshot_balance; derive that from accounts.type when presenting.
-- =======================================================================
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

-- REFRESH MATERIALIZED VIEW CONCURRENTLY mv_ledger_entries ;
-- SELECT * FROM mv_ledger_entries;


-- ============================================================================
-- MATERIALIZED VIEW OF TRIAL BALANCE
-- ...and a balance query. "balance" is the account's NATURAL balance:
--   ASSET/EXPENSE   = debits - credits
--   everything else = credits - debits      (so Equity shows POSITIVE after funding)
-- ================================================================================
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

--REFRESH MATERIALIZED VIEW CONCURRENTLY mv_trial_balance ;
--SELECT * FROM mv_trial_balance;


-- ===========================
-- account_balance_projection
-- Ran after every insert 
-- =============================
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



-- ==============================================
-- Reverse a journal entry transaction
-- =============================================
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


-- ================================================
-- Returns a transactions and its journal entries
-- ===============================================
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

-- ============================
--- Returns an account balance 
-- =============================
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


-- ===============================================
-- Return all the accounts belonging to a tenant
-- ==============================================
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


-- ===========================
-- Post entries to the ledger
-- ==========================
CREATE OR REPLACE FUNCTION post_ledger (
    p_tenant_id VARCHAR(64),
    p_memo VARCHAR(512),
    p_idempotency_key VARCHAR(255),
    p_lines JSONB
) RETURNS UUID 
LANGUAGE plpgsql
AS $$
DECLARE
    v_tx_id UUID;
BEGIN
    INSERT INTO ledger_transactions(tenant_id, memo, idempotency_key)
    VALUES (p_tenant_id, p_memo, p_idempotency_key)
    ON CONFLICT ON CONSTRAINT uq_transactions_tenant_idempotency DO NOTHING 
    RETURNING id INTO v_tx_id; 

    IF v_tx_id IS NULL THEN 
        SELECT id INTO v_tx_id
        FROM ledger_transactions
        WHERE tenant_id = p_tenant_id
            AND idempotency_key = p_idempotency_key;

        RETURN v_tx_id;
    END IF;

    INSERT INTO ledger_entries (
        tenant_id,
        transaction_id, 
        account_Id, 
        sub_ref, 
        debit, 
        credit
    )
    SELECT 
        p_tenant_id, 
        v_tx_id, 
        (line->>'accountId')::UUID, 
        line->>'subRef', 
        COALESCE((line->>'debit')::BIGINT, 0),
        CoALESCE((line->>'credit')::BIGINT, 0)
    FROM jsonb_array_elements(p_lines) AS line;

    RETURN v_tx_id;
END; 
$$;
