package com.gregomebije.ledger;

import com.jayway.jsonpath.JsonPath;

import org.springframework.jdbc.core.JdbcTemplate;
import org.springframework.test.web.servlet.MockMvc;
import org.springframework.test.web.servlet.MvcResult;
import org.springframework.test.web.servlet.ResultActions;
import org.springframework.http.MediaType;
import org.springframework.mock.web.MockHttpServletResponse;

import static org.springframework.test.web.servlet.request.MockMvcRequestBuilders.post;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.jsonPath;
import static org.springframework.test.web.servlet.result.MockMvcResultMatchers.status;

import java.util.ArrayList;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.UUID;
import java.util.concurrent.CountDownLatch;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;

public class TestHelper {

    private MockMvc mockMvc;
    private JdbcTemplate jdbc; 

    public TestHelper(MockMvc mockMvc, JdbcTemplate jdbc) {
        this.mockMvc = mockMvc;
        this.jdbc = jdbc;
    }

    public void register(String email, String password, String tenantId, String tenantName) throws Exception {
        mockMvc.perform(post("/api/onboarding/v1/user")
            .contentType(MediaType.APPLICATION_JSON)
            .content("""
              {"email":"%s", "password":"%s", "firstName":"F", "lastName":"L"}"""
                .formatted(email, password)))
            .andExpect(status().isCreated());
        mockMvc.perform(post("/api/onboarding/v1/tenant").contentType(MediaType.APPLICATION_JSON)
            .content("""
              {"tenantId":"%s", "tenantName":"%s", "email":"%s"}"""
                .formatted(tenantId, tenantName, email)))
            .andExpect(status().isCreated());
    }

    public String login(String tenantId, String email, String password) throws Exception {
        MvcResult r = mockMvc.perform(post("/api/onboarding/v1/login")
            .contentType(MediaType.APPLICATION_JSON)
            .content("""
              {"tenantId":"%s", "email":"%s", "password":"%s"}"""
              .formatted(tenantId, email, password))) 
            .andExpect(status().isOk())
            .andExpect(jsonPath("$.accessToken").exists()).andReturn();
        return "Bearer " + JsonPath.<String>read(r.getResponse().getContentAsString(), "$.accessToken");
    }

    public String createAccount(String token, String code, String name, String type, String ccy) throws Exception {
        MvcResult r = mockMvc.perform(post("/api/ledger/v1/accounts")
            .header("Authorization", token)
            .contentType(MediaType.APPLICATION_JSON)
            .content("""
                {"accountCode":"%s", "name":"%s", "type":"%s", "currency":"%s"}"""
                .formatted(code, name, type, ccy)))
            .andExpect(status().isCreated()).andReturn();
        return r.getResponse().getContentAsString().replace("Account created: ", "");    
    }

    public String tx(String key, String memo,  String debitAccId, long debit,    
        String creditAccId, long credit) {
            return """
                {"memo":"%s", "idempotencyKey":"%s", "lines":[
                 {"accountId":"%s", "subRef":"", "debit":%d, "credit":0},
                 {"accountId":"%s", "subRef":"", "debit":0, "credit":%d}]}"""
                .formatted(memo, key, debitAccId, debit, creditAccId, credit);
    }

    public ResultActions postTx(String token, String body) throws Exception {
        return mockMvc.perform(post("/api/ledger/v1/entries")
            .header("Authorization", token)
            .contentType(MediaType.APPLICATION_JSON)
            .content(body));
    }

    public String uuid() {
        return UUID.randomUUID().toString();
    }

    public List<String> tables() {
        return jdbc.queryForList("SELECT tablename FROM pg_tables "
            + "WHERE schemaname = 'public' AND tablename <> 'flyway_schema_history'", String.class);
    }

    public Map<String, Long> rowCounts() {
        Map<String, Long> counts = new LinkedHashMap<>();
        for (String table : tables()) {
            counts.put(table, jdbc.queryForObject("SELECT count(*) FROM \"" + table + "\"", Long.class));
        }
        return counts;
    }

    /* Which tables grew, and by how many rows */
    public Map<String, Long> difference(Map<String, Long> before, 
        Map<String, Long> after) {
            Map<String, Long> added = new LinkedHashMap<>();
            for (String table : after.keySet()) {
                long change = after.get(table) - before.get(table);
                if (change != 0) {
                    added.put(table, change);
                }
            }
        return added; 
    }

    /* Every row of every table as text, to prove that nothing changed*/
    public Map<String, List<String>> databaseContents() {
        Map<String, List<String>> contents = new LinkedHashMap<>();
        for (String table: tables()) {
            contents.put(table, jdbc.queryForList(
                "SELECT row_data::text FROM \"" + table + "\" AS row_data ORDER BY 1", String.class));
        }
        return contents;
    }

    public List<MockHttpServletResponse> postAtTheSameTime(int howMany, 
        String token, String body) throws Exception {
            CountDownLatch everyoneReady = new CountDownLatch(howMany);
            CountDownLatch startSignal = new CountDownLatch(1);

            try(ExecutorService threads = Executors.newFixedThreadPool(howMany)) {
                List<Future<MockHttpServletResponse>> running = new ArrayList<>();
                for (int i = 0; i < howMany; i++) {
                    running.add(threads.submit(() -> {
                        everyoneReady.countDown();
                        startSignal.await();
                        return postTx(token, body).andReturn().getResponse();
                    }));
                }
                everyoneReady.await();
                startSignal.countDown();

                List<MockHttpServletResponse> responses = new ArrayList<>();
                for (Future<MockHttpServletResponse> future : running) {
                    responses.add(future.get(60, TimeUnit.SECONDS));                    
                }
                return responses; 
            }
    }
     
}