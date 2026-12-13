package com.gregomebije.ledger.controller;

import com.gregomebije.ledger.service.*;
import com.gregomebije.ledger.dto.Models.*;
import org.springframework.http.HttpStatus;
import org.springframework.http.ResponseEntity;
import org.springframework.web.bind.annotation.*;

@RestController
@RequestMapping("/api/v1/onboarding")
public class AuthController {

    private final OnboardingService onboardingService;

    public AuthController(OnboardingService onboardingService) {
        this.onboardingService = onboardingService;
    }

    @PostMapping("/user")
    public ResponseEntity<String> registerUser(@RequestBody CreateUserRequest request) {
        onboardingService.registerUser(request);
        return ResponseEntity.status(HttpStatus.CREATED).body("User organization enrolled successfully");    
    }

    @PostMapping("/tenant")
    public ResponseEntity<String> registerTenant(@RequestBody CreateTenantRequest request) {
        onboardingService.registerTenant(request);
        return ResponseEntity.status(HttpStatus.CREATED).body("Tenant added to user organization");    
    }

    @PostMapping("/login")
    public ResponseEntity<LoginResponse> login(@RequestBody LoginRequest request) {
        String token = onboardingService.login(request);
        LoginResponse response = new LoginResponse(token);
        return ResponseEntity.ok(response);
    }
}