package com.gregomebije.ledger.repository;

import java.util.*;

import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.stereotype.Repository;

import com.gregomebije.ledger.model.Account;

@Repository
public interface AccountRepository extends JpaRepository<Account, UUID> {
    Optional<Account> findByTenantIdAndId(String tenantId, UUID id);
    List<Account> findAllByTenantId(String tenantId);
    boolean existsByTenantIdAndId(String tenantId, UUID id);
}
