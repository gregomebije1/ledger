package com.gregomebije.ledger;

import java.util.*;
import java.math.BigDecimal;

import com.jayway.jsonpath.JsonPath;
import org.junit.jupiter.api.*;
import org.springframework.beans.factory.annotation.Autowired;
import org.springframework.boot.test.context.SpringBootTest;
import org.springframework.boot.webmvc.test.autoconfigure.AutoConfigureMockMvc;
import org.springframework.http.MediaType;
import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.mock.web.MockHttpServletResponse;
import org.springframework.test.context.*;
import org.springframework.test.web.servlet.*;
import org.testcontainers.postgresql.PostgreSQLContainer;
import org.testcontainers.junit.jupiter.*;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.*;
import static org.assertj.core.api.Assertions.assertThat;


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

    @Test @Order(3) @DisplayName("Invariant 2: unbalanced transaction rejected; balanced accepted")
    void atomicTransaction() throws Exception {
        testHelper.postTx(token1, testHelper.tx("unbalanced-1", "bad", greg, 100000, sam, 50000)).andExpect(status().isBadRequest());
        testHelper.postTx(token1, testHelper.tx("fund-greg-1", "Fund Greg", greg, 100000, sam, 100000)).andExpect(status().isCreated());
    }

    @Test @Order(4) @DisplayName("Invariant 2: rejected transaction left nothing behind (key reusable)")
    void rejectedPostingLeavesNoTrace() throws Exception {
        // "unbalanced-1" failed earlier; if a header had leaked, this would now be 409.
        testHelper.postTx(token1, testHelper.tx("unbalanced-1", "now balanced", greg, 500, sam, 500)).andExpect(status().isCreated());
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

    @Test @Order(7) @DisplayName("Invariant 6: Login with wrong tenant or password -> 400")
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

    @Test @Order(8)
    @DisplayName("Property: books balance after random entries")
    void booksBalanceAfterRandomEntries() throws Exception {
        // Set -Dledger.seed=123 to replay a failing run
        // ./mvnw test -Dledger.seed=123
        // or ./mvnw test -DargLine="-Dledger.seed=123"
        long seed = Long.getLong("ledger.seed", System.nanoTime());
        Random random = new Random(seed);

        // Fresh tenant, so earlier tests don't affect the expected balances
        testHelper.register("random@example4.com", "password", "tenant-4", "Tenant-4 ltd");
        String token = testHelper.login("tenant-4", "random@example4.com", "password");

        List<String> accounts = List.of(
                testHelper.createAccount(token, "1001", "Cash", "ASSET", "USD"),
                testHelper.createAccount(token, "1002", "Wallet A", "ASSET", "USD"),
                testHelper.createAccount(token, "1003", "Wallet B", "ASSET", "USD"),
                testHelper.createAccount(token, "3001", "Equity", "EQUITY", "USD"));

        Map<String, Long> expected = new HashMap<>(); // account -> debits minus credits
        accounts.forEach(a -> expected.put(a, 0L)); //Sets initial expected balance to 0

        for (int i = 0; i < 200; i++) {
            int d = random.nextInt(accounts.size());

            /*
                • Picks a random index c for the credit account that can never equal d:
                • random.nextInt(accounts.size() - 1) generates a random offset of 0, 1, or 2.
                • Adding + 1 shifts that offset to 1, 2, or 3 steps forward from d.
                • % accounts.size() wraps the index back around to the start of the list if it goes past the last element (e.g., if d = 3 and offset is 2, (3 + 2) % 4 = 1).
            */
            int c = (d + 1 + random.nextInt(accounts.size() - 1)) % accounts.size(); // never equals d
            
            String debit = accounts.get(d);
            String credit = accounts.get(c);

            int amount = 1 + random.nextInt(1_000_000);
            boolean balanced = random.nextInt(5) != 0; // 4 out of 5 outcomes (80%) are not zero and 1 out of 5 (20%) is zero (invalid)
            int creditAmount = balanced ? amount : amount + 1 + random.nextInt(100); // If false, it deliberately skews the credit by 1 to 100 units so debits no longer equal credits.

            Map<String, Long> before = testHelper.rowCounts();

            int status = testHelper.postTx(token,
                            testHelper.tx(testHelper.uuid(), "random", debit, amount, credit, creditAmount))
                    .andReturn().getResponse().getStatus();

            assertThat(status)
                    .as("seed=%d, entry=%d, debit=%d, credit=%d", seed, i, amount, creditAmount)
                    .isEqualTo(balanced ? 201 : 400);

            if (balanced) {
                expected.merge(debit, (long) amount, Long::sum);
                expected.merge(credit, (long) -amount, Long::sum);
            } else {
                assertThat(testHelper.rowCounts()).as("seed=%d, entry=%d", seed, i).isEqualTo(before);
            }
        }

        // Rule 1: every transaction has at least 2 lines and balances
        Long broken = jdbc.queryForObject("""
                SELECT COUNT(*) FROM (
                    SELECT t.id
                    FROM ledger_transactions t
                    LEFT JOIN ledger_entries e ON e.transaction_id = t.id
                    GROUP BY t.id
                    HAVING COUNT(e.id) < 2 OR SUM(e.debit) <> SUM(e.credit)
                ) x
                """, Long.class);
        assertThat(broken).as("seed=%d", seed).isZero();

        for (String account : accounts) {
            // Rule 2: the ledger matches the test's own calculation
            Long actual = jdbc.queryForObject("""
                    SELECT COALESCE(SUM(debit - credit), 0)
                    FROM ledger_entries WHERE account_id = ?::uuid
                    """, Long.class, account);
            assertThat(actual).as("ledger, seed=%d, account=%s", seed, account)
                    .isEqualTo(expected.get(account));

            // Rule 3: the balance projection agrees too
            Long projected = jdbc.queryForObject("""
                    SELECT COALESCE(SUM(total_debits - total_credits), 0)
                    FROM account_balance_projection WHERE account_id = ?::uuid
                    """, Long.class, account);
            assertThat(projected).as("projection, seed=%d, account=%s", seed, account)
                    .isEqualTo(expected.get(account));
        }
    }

}