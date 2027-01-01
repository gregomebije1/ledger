package com.gregomebije.ledger.controller;

import org.springframework.http.*;
import org.springframework.web.bind.annotation.*;

import com.gregomebije.ledger.service.*;
import com.gregomebije.ledger.dto.Models.*;

@RestController
@RequestMapping("/api/onboarding/v1")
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