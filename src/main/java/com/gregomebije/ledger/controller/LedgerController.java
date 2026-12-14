package com.gregomebije.ledger.controller;

import jakarta.validation.Valid;
import org.springframework.http.*;
import org.springframework.web.bind.annotation.*;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import io.swagger.v3.oas.annotations.Operation;
import io.swagger.v3.oas.annotations.tags.Tag;
import io.swagger.v3.oas.annotations.security.SecurityRequirement;
import java.util.Map;
import java.util.List;
import java.time.Instant;

import org.springframework.dao.DataAccessException;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;
import tools.jackson.databind.ObjectMapper;

import com.gregomebije.ledger.service.*;
import com.gregomebije.ledger.dto.Models.*;

@RestController
@RequestMapping("/api/ledger/v1")
@SecurityRequirement(name = "Bearer Authentication")  
@Tag(name = "Ledger Operations", description = "Create accounts, post transactions")   
public class LedgerController {
    private final LedgerService ledgerService;

    public LedgerController(LedgerService ledgerService) {
        this.ledgerService = ledgerService;
    }

    @PostMapping("/accounts")
    @Operation(summary = "Accounts", description = "Create new account ledgers")
    public ResponseEntity<String> createAccount(
            @RequestHeader(value = "Authorization", required = false) String authorization,
            @RequestBody CreateAccountRequest request
    ) {
        if (authorization == null || !authorization.startsWith("Bearer ")) {
            return ResponseEntity.status(HttpStatus.UNAUTHORIZED).build();
        }
        String accountId = ledgerService.createAccount(request);
        return ResponseEntity.status(HttpStatus.CREATED).body("Account created: " + accountId);
    }

    @Operation(summary = "", description = "Record one balanced entry")
    @PostMapping("/entries")
    public ResponseEntity<String> postLedger(
            @RequestHeader(value = "Authorization", required = false) String authorization,
            @RequestBody CreateLedgerRequest request) {
        if (authorization == null || !authorization.startsWith("Bearer ")) {
            return ResponseEntity.status(HttpStatus.UNAUTHORIZED).build();
        }

        String txId = ledgerService.postLedger(request);
      
        return ResponseEntity.status(HttpStatus.CREATED).body("Ledger entry balance block recorded successfully: " + txId);
    }



    @Operation(summary = "Reverse a transaction", description = "Record the mirror image of an earlier entry")
    @PostMapping("/entries/reversal/{id}")
    public ResponseEntity<ReversalResponse> reversal(@PathVariable("id") String id,
        ReversalRequest request) throws RuntimeException
    {
        return ResponseEntity.accepted().body(ledgerService.reverse(id, request));
    }
    
    @GetMapping("/entries/{id}")
    @Operation(summary = "..", description="Return a transaction with its lines")
    public ResponseEntity<TransactionResponse> getTransactionEntries(
        @PathVariable("id") String id) {
            return ResponseEntity.status(HttpStatus.OK).body(ledgerService.getTransactions(id));
    }

   

   @Operation(
        summary = "Get account or sub-ledger balance",
        description = "Balance of an account, optionally filtered by sub_ref, optionally at a past point in time"
    )
    @GetMapping("/balances")
    public ResponseEntity<BalanceResponse> balances(
            @RequestParam("account_id") String accountId,
            @RequestParam(value = "sub_ref", required = false) String subRef,
            @RequestParam(value = "as_of", required = false) Instant asOf) {

        return ResponseEntity.ok(ledgerService.getBalance(accountId, subRef, asOf));
    }

      @Operation(
        summary = "List accounts",
        description = "Returns the chart of accounts for a tenant, optionally filtered by account type or active status"
    )
    @GetMapping("/accounts")
    public ResponseEntity<List<AccountResponse>> getAccounts(
            @RequestParam("tenant_id") String tenantId,
            @RequestParam(value = "type", required = false) AccountResponse.AccountType type,
            @RequestParam(value = "is_active", required = false) Boolean isActive) {

        return ResponseEntity.ok(ledgerService.getAccounts(tenantId, type, isActive));
    }
}