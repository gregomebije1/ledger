package com.gregomebije.ledger;

import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.*;

import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.test.context.DynamicPropertyRegistry;
import org.springframework.test.context.DynamicPropertySource;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.junit.jupiter.Container;
import org.testcontainers.junit.jupiter.Testcontainers;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;
import static org.assertj.core.api.Assertions.assertThat;

import java.util.List;
import java.util.Map;

/** Requires Docker. Runs Flyway migrations on Postgres. */
@SpringBootTest
@AutoConfigureMockMvc
@Testcontainers
@TestMethodOrder(MethodOrderer.OrderAnnotation.class)
class LedgerSystemIntegrationTests {

    @Container
    static PostgreSQLContainer postgres = new PostgreSQLContainer("postgres:16-alpine");

    @DynamicPropertySource
    static void props(DynamicPropertyRegistry r) {
        r.add("spring.datasource.url", postgres::getJdbcUrl);
        r.add("spring.datasource.username", postgres::getUsername);
        r.add("spring.datasource.password", postgres::getPassword);
        r.add("spring.datasource.driver-class-name", () -> "org.postgresql.Driver");
    }

    @Autowired MockMvc mockMvc;
    @Autowired JdbcTemplate jdbc; 

    static String token1, token2, token3;
    static String greg, sam, bWallet;

    private TestHelper testHelper;

    private static final int DUPLICATE_STATUS = 409;

    @BeforeEach
    void setup() {
        testHelper = new TestHelper(mockMvc, jdbc);
    }
 
    @Test @Order(1)
    @DisplayName("Tenant 1: register user, tenant, login, create accounts")
    void tenant1Onboarding() throws Exception {
        testHelper.register("johndoe@example1.com", "password", "tenant-1", "Tenant-1 ltd");
        token1 = testHelper.login("tenant-1", "johndoe@example1.com", "password");
        greg = testHelper.createAccount(token1, "1001", "Greg wallet", "ASSET", "USD");
        sam = testHelper.createAccount(token1, "1002", "Sam wallet", "ASSET", "USD");
        testHelper.createAccount(token1, "3001", "Equity (USD)", "EQUITY", "USD");
    }

    @Test @Order(2) 
    @DisplayName("Auth: missing bearer token -> 401")
    void unauthenticated() throws Exception {
        mockMvc.perform(post("/api/ledger/v1/accounts").contentType(MediaType.APPLICATION_JSON)
                .content("""
                    {"accountCode":"9","name":"x","type":"ASSET","currency":"USD"}"""))
                .andExpect(status().isUnauthorized());
    }

    @Test @Order(3) @DisplayName("Invariant 1: unbalanced transaction rejected; balanced accepted")
    void doubleEntry() throws Exception {
        testHelper.postTx(token1, testHelper.tx("unbalanced-1", "bad", greg, 100000, sam, 50000)).andExpect(status().isBadRequest());
        testHelper.postTx(token1, testHelper.tx("fund-greg-1", "Fund Greg", greg, 100000, sam, 100000)).andExpect(status().isCreated());
    }

    @Test @Order(4) @DisplayName("Invariant 2: rejected transaction left nothing behind (key reusable)")
    void rejectedPostingLeavesNoTrace() throws Exception {
        // "unbalanced-1" failed earlier; if a header had leaked, this would now be 409.
        testHelper.postTx(token1, testHelper.tx("unbalanced-1", "now balanced", greg, 500, sam, 500)).andExpect(status().isCreated());
    }

    @Test @Order(5) @DisplayName("Invariant 7: replaying an idempotency key does not create a second posting")
    void idempotency() throws Exception {
        // No double posting - Current implementation rejects every replay with 409. 
       testHelper.postTx(token1, 
            testHelper.tx("fund-greg-1", "Fund Greg", greg, 100000, sam, 100000)).andExpect(status().isConflict());
        // Same key, different payload must also be rejected.
        testHelper.postTx(token1, 
            testHelper.tx("fund-greg-1", "Different", greg, 7, sam, 7)).andExpect(status().isConflict());
    }

    @Test @Order(6) @DisplayName("Invariant 6: tenant 2 cannot touch tenant 1's accounts; same account numbers allowed")
    void tenantIsolation() throws Exception {
        testHelper.register("janeme@example2.com", "password", "tenant-2", "Tenant-2 ltd");
        token2 = testHelper.login("tenant-2", "janeme@example2.com", "password");
        bWallet = testHelper.createAccount(token2, "1001", "B wallet", "ASSET", "USD"); // same number as tenant 1: OK
        String bEquity = testHelper.createAccount(token2, "3001", "B equity", "EQUITY", "USD");

        testHelper.postTx(token2, 
            testHelper.tx("illegal-cross-tx", "cross", greg, 5000, bWallet, 5000)).andExpect(status().isBadRequest());
        testHelper.postTx(token2, 
            testHelper.tx("legit-t2", "own accounts", bWallet, 5000, bEquity, 5000)).andExpect(status().isCreated());
    }

    @Test @Order(7) @DisplayName("Login with wrong tenant or password -> 400")
    void badLogin() throws Exception {
        mockMvc.perform(post("/api/onboarding/v1/login").contentType(MediaType.APPLICATION_JSON)
                .content("""
                    {"tenantId":"tenant-2","email":"johndoe@example1.com","password":"password"}"""))
                .andExpect(status().isBadRequest());
        mockMvc.perform(post("/api/onboarding/v1/login").contentType(MediaType.APPLICATION_JSON)
                .content("""
                    {"tenantId":"tenant-1","email":"johndoe@example1.com","password":"wrong"}"""))
                .andExpect(status().isBadRequest());
    }

    @RepeatedTest(3) // a race problem may not show up the first time
    @DisplayName("50 concurrent requests with one idempotency key -> one entry, 49 duplicates")
    void fiftyConcurrentRequestsWithTheSameKey() throws Exception {
        //Tenant tenant = createTenant();

        testHelper.register("tenant3@example.com", "password", "tenant-3", "Tenant-3 ltd");
        token3 = testHelper.login("tenant-3", "tenant3@example.com", "password");
        String debitAccount = testHelper.createAccount(token3, "1004", "Wallet3", "ASSET", "USD");
        String creditAccount = testHelper.createAccount(token3, "4001", "Wallet4", "EQUITY", "USD");
        
        //First find out which rows ONE entry adds 
        Map<String, Long> start = testHelper.rowCounts();
        String single = testHelper.tx(testHelper.uuid(), "Test", debitAccount, 2500, creditAccount, 2500);

        assertThat(testHelper.postTx(token3, single).andReturn().getResponse().getStatus()).isEqualTo(201);

        Map<String, Long>rowsForOneEntry = testHelper.difference(start, testHelper.rowCounts());
        assertThat(rowsForOneEntry).isNotEmpty();

        //Then send another entery 50 times at once
        String body = testHelper.tx(testHelper.uuid(), "Test", debitAccount, 2500, creditAccount, 2500);
        Map<String, Long> before = testHelper.rowCounts();

        List<MockHttpServletResponse> responses = testHelper.postAtTheSameTime(50, token3, body);
        
        assertThat(responses).filteredOn(r->r.getStatus() == 201).hasSize(1);
        assertThat(responses).filteredOn(r->r.getStatus() == DUPLICATE_STATUS).hasSize(49);
        
        //50 requests added exactly as many rows as one request
        assertThat(testHelper.difference(before, testHelper.rowCounts())).isEqualTo(rowsForOneEntry);
    }
}