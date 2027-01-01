package com.gregomebije.ledger.repository;

import java.util.Optional;
import java.util.UUID;

import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.stereotype.Repository;
import org.springframework.data.jpa.repository.Query;
import org.springframework.data.repository.query.Param;

import com.gregomebije.ledger.model.LedgerTransaction;

@Repository
public interface LedgerTransactionRepository extends JpaRepository<LedgerTransaction, UUID> {
    Optional<LedgerTransaction> findByTenantIdAndId(String tenantId, UUID id);
    Optional<LedgerTransaction> findByTenantIdAndIdempotencyKey(String tenantId, String idempotencyKey);
    boolean existsByTenantIdAndIdempotencyKey(String tenantId, String idempotencyKey);

    @Query(
        value = "SELECT post_ledger(:tenantId, :memo, :idempotencyKey, CAST(:lines AS jsonb))",
        nativeQuery = true
    )
    UUID postLedger(
        @Param("tenantId") String tenantId, 
        @Param("memo") String memo, 
        @Param("idempotencyKey") String idempotencyKey, 
        @Param("lines") String linesJson
    );
}
