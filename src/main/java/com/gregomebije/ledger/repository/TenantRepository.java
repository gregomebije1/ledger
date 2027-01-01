package com.gregomebije.ledger.repository;

import java.util.Optional;

import org.springframework.data.jpa.repository.JpaRepository;
import org.springframework.stereotype.Repository;

import com.gregomebije.ledger.model.Tenant;

@Repository
public interface TenantRepository extends JpaRepository<Tenant, String> {
    <Optional>Tenant findById(long id);
	
}
