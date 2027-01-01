# Multi-Tenant Distributed Double-Entry Ledger

A double entry ledger service that records money movements as **balanced debit and credit lines grouped into transactions**, scoped per tenant. This project explores how to enforce financial correctness in a double entry ledger using using **double-entry accounting, immutable journal entries, idempotency, concurrency, transaction boundaries, and tenant isolation**. This system is built in Java 21, Spring Boot and PostgreSQL but the ideas/concepts demonstrated can be used with any tool/technology/framework. 


## Problem

The Ledger service of a distributed financial/money system must preserve a consistent record of every movement of value. A partial write, unbalanced transaction, or overwritten historical entry, concurrent duplicate requests, lost acknowledgement, crashes and network failures can compromise balances, lead to financial losses and make reconciliation almost impossible. 

## Solution
This portfolio project shows how the ledger service which is usually a part of a distributed financial system can be trust worthy by adhering to three principles:
- No inventend data: Don't create money. We ensure this through idempotency, deduplication and reconciliation
- No lost data: Dont loose money. Full precision (or Integer based), at-least-once delivery, event sourcing, append only audit-trails, immutablitly
- No trust: Verify everything, webhooks etc, cross-checking data across sources and failing loudly. Testing correctness at application and database boundaries
 
The ledger system incorporates distributed system concepts(saga patterns, idempotency, event streaming, reconciliation) because they matter when dealing with money. A retry in a payment system if not well handled will lead to double counting. 

## Invariants

### 1. Double-entry accounting - Every posted transaction balances

Within each transaction and currency, total debits must equal total credits. A transaction must never commit with missing, partial, or unbalanced journal entries. A database deferred trigger is used to reject unbalanced transactions

$$
\forall c,\quad \sum \text{Debits}_{c} = \sum \text{Credits}_{c}
$$
where c = currency, otherwise, a USD debit could incorrectly balance against a GBP credit.


### 2. Transactional integrity - A posting is atomic

A transaction uses a header-and-lines model:

- `ledger_transactions table` stores transaction-level metadata and correlation or idempotency information.
- `ledger_entries table` records the individual monetary movements associated with the transaction.

The transaction header, all journal lines, and the idempotency result commit together or roll back together.

### 3. Append-only financial history - Posted history is immutable

Append-only, with reversing entries for corrections. UPDATE and DELETE statements are revoked in the Database; and balances are enforced in the database.
No editing or deleting posted journal lines. Corrections use new, linked reversal or adjustment transactions.
Historical entries are not be silently overwritten to correct a balance. Any financial adjustments require generating an independent balancing row entry.


### 4. Monetary precision

Amounts are represented in integer minor units, such as pounds, rather than binary floating-point values. This avoids common floating-point rounding errors in monetary arithmetic.

### 6. Tenant isolation - Tenant boundaries are enforced

The API model includes tenant-scoped access to ledger accounts and transactions. `Tenant A` cannot read, write, or infer the existence of accounts owned by `Tenant B`. Tenant identity and authorization must be enforced at the service and database boundaries, not merely assumed from an account identifier supplied by a caller.


### 7. Retries do not duplicate financial effects - Idempotency

Repeating a request with the same idempotency key and same payload returns the original result. Reusing that key with a different payload is rejected. 

## Architecture 
```
REST API 
Authentication . validation . idempotency key
      |
      |
     \|/

Spring Boot Application
Account Service . posting service . hold service
Tenant context . authorization . domain rules
      |
      |  
     \|/
PostgreSQL
Constraints - row locks - atomic posting - immuatable journal
     
```

## DB Schema
/src/main/resources/db/migration/V1__init_multitenant_ledger.sql

## API examples
### Create ledger accounts for tenant-1
```
curl -X POST "http://localhost:8081/api/v1/ledgers/accounts" \
-H "Authorization: Bearer token" \
-H "Content-Type: application/json" \
-H "Accept: application/json" \
-d '{"accountNumber": "1001", 
     "name": "Alice wallet",
     "type": "ASSET",
     "currency": "USD"}'


curl -X POST "http://localhost:8081/api/ledger/v1/accounts" \
-H "Authorization: Bearer token" \
-H "Content-Type: application/json" \
-H "Accept: application/json" \
-d '{"accountNumber": "1002", 
     "name": "Bob wallet",
     "type": "ASSET",
     "currency": "USD"}'

```

### Posting a balanced transaction
```
curl -X POST "http://localhost:8080/api/ledger/v1/entries" \
-H "Authorization: Bearer token" \
-H "Content-Type: application/json" \
-H "Accept: application/json" \
-d '{
  "idempotencyKey": "fund-alice-1",
  "description": "Fund Alice",
  "lines": [
    {
      "accountId": "d880a0fe-ce74-4877-98f9-73dbb2ffe46b",
      "debit": 100000,
      "credit": 0
    },
    {
      "accountId": "40eb54c1-291b-4986-a51e-00bf2e99a40e",
      "debit": 0,
      "credit": 100000
    }
  ]
}'
```
    
## Testing (Financial and Distributed)

| Test | Description | Type (Single Node or Distributed) | Status(Passed, Failed, Not implemented) |
| --- | --- | --- | --- |
| Double-entry invariant | Unbalanced entry is rejected. Debits must equal to Credits	| Single | &#x2705; | 
| Atomicity	| A bad second line saves nothing	| Single | &#x2705; |
| Idempotency	| Same entry posted twice is saved once	| Single | &#x274C; |
| Concurrent idempotency | 50 posts with one key | Single |  &#x274C; |
| Tenant isolation | No posting to another's accounts| Single | &#x2705; |
| Property-based	| Books balance after random entries|	Single |  &#x274C; |
| Lost acknowledgement |Retry after a lost reply	| Distributed |  &#x274C; |
| Crash recovery| Killed after saving, then retried |	Distributed|  &#x274C; |


## Commands

- `docker compose up -d`                                    - Start the application
- `docker exec -it dev-postgres psql -U postgres`           - Log in to a postgres instance
- `docker compose down -v`                                  - Shutdown the applcation
- `./mvnw test`                                             - Run tests
- `docker compose up -d --build ledger`                     - Rebuilds the jar/image and recreates the container
- `docker compose logs -f ledger`                           - View logs
- http://localhost:8081/swagger-ui/index.html               - Swagger UI



## References
- [fintech-engineering-handbook](https://handbook.fintechengineer.io/)
- https://www.moderntreasury.com/journal/accounting-for-developers-part-ii


## Related projects
A Separate repository that uses this service: [wallet-engine](https://github.com/gregomebije1/wallet)


