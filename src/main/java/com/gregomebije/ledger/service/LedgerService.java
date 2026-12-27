package com.gregomebije.ledger.service;

import org.slf4j.Logger; 
import org.slf4j.LoggerFactory;
import java.util.UUID;
import java.util.List;
import java.time.Instant;
import tools.jackson.core.JacksonException;
import tools.jackson.databind.json.JsonMapper;
import java.io.UncheckedIOException;
import java.sql.Types;
import java.time.OffsetDateTime;
import java.time.ZoneOffset;
import java.util.Optional;
import org.springframework.http.HttpStatus;

import org.springframework.stereotype.Service;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.transaction.annotation.Transactional;
import org.springframework.web.server.ResponseStatusException;

import com.gregomebije.ledger.dto.Models.*;
import com.gregomebije.ledger.model.*;
import com.gregomebije.ledger.utility.LedgerValidator;
import com.gregomebije.ledger.utility.TenantContext;
import com.gregomebije.ledger.repository.AccountRepository;
import com.gregomebije.ledger.repository.LedgerTransactionRepository; 
import com.gregomebije.ledger.repository.TenantRepository;
import com.gregomebije.ledger.repository.LedgerRepository;

@Service
public class LedgerService {

    private final LedgerValidator validator;
    private final AccountRepository accountRepository;
    private final LedgerTransactionRepository transactionRepository;
    private final TenantRepository tenantRepository;
    private static final Logger logger = LoggerFactory.getLogger(LedgerService.class);
    private final LedgerRepository ledgerRepository;
    private final JsonMapper jsonMapper;

    public LedgerService(LedgerValidator validator, 
        TenantRepository tenantRepository,
        AccountRepository accountRepository, 
        LedgerTransactionRepository transactionRepository,
        LedgerRepository ledgerRepository,
        JsonMapper jsonMapper) {
        this.validator = validator;
        this.tenantRepository = tenantRepository;
        this.accountRepository = accountRepository;
        this.transactionRepository = transactionRepository;
        this.ledgerRepository = ledgerRepository;
        this.jsonMapper = jsonMapper;
    }

    @Transactional
    public String createAccount(CreateAccountRequest dto) {
        String currentTenant = TenantContext.getTenantId(); 

        Tenant tenant = tenantRepository.findById(currentTenant).get();
        Account account = Account.builder()
                .tenant(tenant) 
                .accountCode(dto.accountCode())
                .name(dto.name())
                .type(AccountType.valueOf(dto.type().toUpperCase()))
                .currency(dto.currency())
                .build();
        Account savedAccount = accountRepository.save(account);
        return savedAccount.getId().toString();
    }

    @Transactional
    public String postLedger(CreateLedgerRequest dto) {
        validator.validate(dto.lines());
        String currentTenant = TenantContext.getTenantId(); // Gather explicitly from request context container

        if (!tenantRepository.existsById(currentTenant)) {
            throw new IllegalArgumentException("Tenant not found.");
        }
        for (LedgerLine line : dto.lines()) {
            if (!accountRepository.existsByTenantIdAndId(currentTenant, 
                UUID.fromString(line.accountId()))) {
                   throw new IllegalArgumentException("Account not found under this Tenant"); 
                }
        }
        String linesJson = jsonMapper.writeValueAsString(dto.lines());

        UUID transactionId = transactionRepository.postLedger(
            currentTenant, 
            dto.memo(),
            dto.idempotencyKey(),
            linesJson
        );
        return transactionId.toString();
    }

    @Transactional
    public String postLedgerAndFail(String tenantId, CreateLedgerRequest request) {
        validator.validate(request.lines());
        throw new RuntimeException("Forced rollback for test");
    }

    @Transactional
    public ReversalResponse reverse(String reverseIdemKey, ReversalRequest request) {
        String result = ledgerRepository.reverse(
            TenantContext.getTenantId(),
            request.idempKey(),
            reverseIdemKey, 
            request.reason());
        if (result.equalsIgnoreCase("not_found")) {
           throw new RuntimeException("Idempotency not found: " + reverseIdemKey);
        }
        return new ReversalResponse(request.idempKey(), reverseIdemKey, result);
    }

   @Transactional(readOnly = true)
    public TransactionResponse getTransactions(String entryId) {
        return ledgerRepository.getTransactions( TenantContext.getTenantId(), entryId)
            .orElseThrow(() -> new ResponseStatusException(
                HttpStatus.NOT_FOUND,
                "Transaction not found: " + entryId
            ));
    }

    @Transactional(readOnly = true)
    public BalanceResponse getBalance(String accountId, String subRef, Instant asOf) {
        return ledgerRepository.getBalance( TenantContext.getTenantId(), accountId, subRef, asOf)
            .orElseThrow(() -> new ResponseStatusException(
                HttpStatus.NOT_FOUND,
                "Account not found: " + accountId
            ));
    }

    @Transactional(readOnly = true)
    public List<AccountResponse> getAccounts(
            String tenantId,
            AccountResponse.AccountType type,
            Boolean isActive) {
        return ledgerRepository.getAccounts(tenantId, type, isActive);
    }
}
