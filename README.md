# Multi-Tenant Double-Entry Ledger

A Java 21, Spring Boot and PostgreSQL service that records money movements as **balanced debit and credit lines grouped into transactions**, scoped per tenant. This project explores how to enforce financial correctness at the data layer using **double-entry accounting, immutable journal entries, transaction boundaries, and tenant isolation**.
Database constraints and transaction boundaries are especially important because application-level validation alone cannot protect against every invalid write path.

## Problem

Financial systems must preserve a consistent record of every movement of value. A partial write, unbalanced transaction, duplicate request, or overwritten historical entry can compromise balances and make reconciliation difficult.

This project models a ledger service that records monetary movements as balanced debit and credit entries rather than treating a mutable balance field as the source of truth.
 

## Scope and Engineering focus

This is a portfolio engineering project, not a production-deployed banking ledger. 
This project demonstrates work on:
- Financial data modelling and accounting invariants.
- Transactional consistency and failure containment.
- Immutable audit history.
- Integer-based monetary arithmetic.
- API design for ledger operations.
- Testing correctness at application and database boundaries.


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

## Tech choices
- Language and API: 	Java 21+  Spring Boot, Spring MVC
- Persistence: PpstgreSQL, Flyway, JDBC, Hibernate 
- Transactions:	Spring @Transactional, PostgreSQL row locks
- Tenant security:	tenant-scoped authorization
- Testing:	JUnit 5, Testcontainers, real PostgreSQL
- Retry safety:	Database-backed idempotency keys
- Deployment:	Docker, managed PostgreSQL, migration-controlled releases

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


curl -X POST "http://localhost:8081/api/v1/ledgers/accounts" \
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
curl -X POST "http://localhost:8080/api/v1/ledgers/transactions" \
-H "Authorization: Bearer token" \
-H "Content-Type: application/json" \
-H "Accept: application/json" \
-d '{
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
  ],
  "idempotencyKey": "fund-alice-1"
}'
```
    
## Testing and correctness

The testing strategy described in this project focuses on:

- Rejecting transactions whose debit and credit totals do not balance.
- Verifying that invalid operations do not leave partial database writes.
- Checking journal integrity across recorded entries.
- Exercising database-level constraints and transaction behaviour.

## Commands

- `docker compose up -d`                                    - Start the application
- `docker exec -it dev-postgres psql -U postgres`           - Log in to a postgres instance
- `docker compose down -v`                                   - Shutdown the applcation

### Testing 
- `docker compose up -d postgres`                           - Start the database
- `./mvnw test`                                             - Run all the tests
- `./mvnw test -Dtest='!LedgerSystemIntegrationTest'`       - unit tests only, no Docker
- `./mvnw test -Dtest=LedgerSystemIntegrationTest`          - integration test only


## Related projects
A Separate repository that uses this service: [wallet-engine](https://github.com/gregomebije1/wallet)


## Todo
### Holds and available balances - Money cannot be spent twice
The design considers separating available funds from locked funds. A hold reserves value during an operation that has not yet completed, reducing the risk of spending the same funds twice while an external workflow is in progress. Concurrent transfers must not collectively spend more available funds than an account holds. This requires a concurrency-control strategy, not just a balance check.
- serialization or locking

### Asynchronous integration:	Transactional outbox; Kafka when needed
### Observability:	Micrometer, OpenTelemetry, structured logs
### Transactional outbox
```
 |
      |
     \|/
Transactional Outbox
Commited events -> Kafka or another message broker
Notifications . projectsion .reconciliation consumers
```
