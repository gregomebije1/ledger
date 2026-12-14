package com.gregomebije.ledger.repository;

import com.gregomebije.ledger.dto.Models.*;
import java.sql.Types;
import java.time.Instant;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.List;
import java.util.Optional;
import org.springframework.jdbc.core.simple.JdbcClient;
import org.springframework.stereotype.Repository;
import tools.jackson.core.type.TypeReference;
import tools.jackson.databind.ObjectMapper;

@Repository
public class LedgerRepository {

    private final JdbcClient jdbcClient;
    private final ObjectMapper objectMapper;

    public LedgerRepository(JdbcClient jdbcClient, ObjectMapper objectMapper) {
        this.jdbcClient = jdbcClient;
        this.objectMapper = objectMapper;
    }

    public String reverse(
        String tenantId,
        String idemKey,
        String origIdemKey,
        String memo) {
        return jdbcClient.sql("SELECT fn_reverse(:tenantId, :idemKey, :origIdemKey, :memo)")
            .param("tenantId", tenantId)
            .param("idemKey", idemKey)
            .param("origIdemKey", origIdemKey)
            .param("memo", memo)
            .query(String.class)
            .single();
    }

    public Optional<TransactionResponse> getTransactions(String tenantId, String entryId) {
        return jdbcClient.sql("SELECT fn_get_transaction(:tenantId, :entryId)::text")
            .param("tenantId", tenantId)
            .param("entryId", entryId)
            .query((rs, rowNum) -> {
                String json = rs.getString(1);
                return (json == null) ? null : objectMapper.readValue(json, TransactionResponse.class);
            })
            .optional();
    }

    public Optional<BalanceResponse> getBalance(
            String tenantId,
            String accountId,
            String subRef,
            Instant asOf) {

        OffsetDateTime asOfUtc = (asOf != null) ? asOf.atOffset(ZoneOffset.UTC) : null;

        return jdbcClient.sql("SELECT fn_get_balance(:tenantId, :accountId::uuid, :subRef, :asOf)::text")
            .param("tenantId", tenantId)
            .param("accountId", accountId)
            .param("subRef", subRef, Types.VARCHAR)
            .param("asOf", asOfUtc, Types.TIMESTAMP_WITH_TIMEZONE)
            .query((rs, rowNum) -> {
                String json = rs.getString(1);
                return (json == null) ? null : objectMapper.readValue(json, BalanceResponse.class);
            })
            .optional();
    }

    public List<AccountResponse> getAccounts(
            String tenantId,
            AccountResponse.AccountType type,
            Boolean isActive) {

        String typeName = (type != null) ? type.name() : null;

        return jdbcClient.sql("SELECT fn_get_accounts(:tenantId, :type::account_type, :isActive)::text")
            .param("tenantId", tenantId)
            .param("type", typeName, Types.VARCHAR)
            .param("isActive", isActive, Types.BOOLEAN)
            .query((rs, rowNum) -> {
                String json = rs.getString(1);
                if (json == null || json.isBlank()) {
                    return List.<AccountResponse>of();
                }
                return objectMapper.readValue(json, new TypeReference<List<AccountResponse>>() {});
            })
            .single();
    }
}
