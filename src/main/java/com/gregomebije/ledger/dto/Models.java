package com.gregomebije.ledger.dto;

import java.math.BigDecimal;
import java.time.Instant;
import java.util.List;
import java.util.UUID;
import com.fasterxml.jackson.annotation.JsonInclude;
import com.fasterxml.jackson.annotation.JsonProperty;
import java.time.Instant;
import java.util.List;

public final class Models {
     private Models() {}

    //public enum ComplianceTier { TIER_1, TIER_2 }
    public enum LedgerLineType { DEBIT, CREDIT }
    public enum AccountType { 
        ASSET, LIABILITY, EQUITY, REVENUE, EXPENSE;
          
        /** ASSET/EXPENSE are debit; everything else is credit. */
        public boolean isDebitNormal() {
            return this == ASSET || this == EXPENSE;
        }
    }
    public record LoginRequest (  String tenantId,  String email,  String password ) {}

    public record LoginResponse (  String accessToken ) {}

    public record CreateUserRequest (String email,  String password,  String firstName,  String lastName ) {}
  
    public record CreateTenantRequest (  String email, String tenantId,  String tenantName ) {}
    
    public record CreateAccountRequest (  String accountCode,  String name,  String type,  String currency ) {}

    public record CreateLedgerRequest (
        String memo,  
        String idempotencyKey,  
        List<LedgerLine> lines ) {}

    // A line may carry a sub_ref: the customer wallet Id or merchant id
    // That gives per-customer balances inside one account (a sub-ledger) 
    // without creating an account per customer.
    public record LedgerLine(
        String accountId, 
        String subRef, 
        long debit, 
        long credit) {}

    public record ReversalRequest (String idempKey, String reason) {}

    public record ReversalResponse(String idempKey, String reversalOf, String status) {}
     
    public record TransactionResponse(
            @JsonProperty("entry_id")    String entryId,
            @JsonProperty("memo")        String memo,
            @JsonProperty("seq")         long seq,
            @JsonProperty("posted_at")   Instant postedAt,
            @JsonProperty("reversal_of") String reversalOf,
            @JsonProperty("lines")       List<TransactionLine> lines
        ) {
            @JsonInclude(JsonInclude.Include.NON_NULL)
            public record TransactionLine(
                @JsonProperty("account") String account,
                @JsonProperty("sub_ref") String subRef,
                @JsonProperty("debit")   Long debit,
                @JsonProperty("credit")  Long credit
            ) {}
    }


    @JsonInclude(JsonInclude.Include.NON_NULL)
    public record BalanceResponse(
        @JsonProperty("book")          String book,
        @JsonProperty("account")       String account,
        @JsonProperty("sub_ref")       String subRef,
        @JsonProperty("balance")       long balance,
        @JsonProperty("normal_side")   String normalSide,
        @JsonProperty("as_of_seq")     long asOfSeq,
        @JsonProperty("computed_from") String computedFrom
    ) {}

    public record AccountResponse(
        @JsonProperty("id")           UUID id,
        @JsonProperty("tenant_id")    String tenantId,
        @JsonProperty("account_code") String accountCode,
        @JsonProperty("name")         String name,
        @JsonProperty("type")         AccountType type,
        @JsonProperty("currency")     String currency,
        @JsonProperty("is_active")    boolean isActive,
        @JsonProperty("normal_side")  String normalSide,
        @JsonProperty("created_at")   Instant createdAt,
        @JsonProperty("updated_at")   Instant updatedAt
    ) {
        public enum AccountType {
            ASSET, LIABILITY, EQUITY, REVENUE, EXPENSE
        }
    }
}