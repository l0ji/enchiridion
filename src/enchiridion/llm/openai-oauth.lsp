;;;; openai-oauth.lsp --- Sign in with ChatGPT (OpenAI SIWC) OAuth registration.
;;;;
;;;; Uses OpenAI's official open-source token-sharing PKCE flow against
;;;; https://auth.openai.com and targets the public Responses API
;;;; (https://api.openai.com/v1/responses).

(in-package #:enchiridion.llm)

(register-oauth-provider
 :openai-chatgpt
 :name "ChatGPT (OpenAI Sign-In)"
 :flow :pkce-loopback
 :authorize-url "https://auth.openai.com/api/accounts/authorize"
 :token-url "https://auth.openai.com/api/accounts/oauth/token"
 :client-id "dynamic_agent_client"
 :dynamic-registration-p t
 :agent-name-hint "Enchiridion"
 :resource "https://api.openai.com/v1"
 :scopes '("openid" "profile" "email" "offline_access"
           "resource.invoke" "chatgpt.tokens.use.direct")
 :redirect-uri "http://127.0.0.1:1455/auth/callback"
 :documentation "OAuth 2.0 + PKCE (S256) flow for using a ChatGPT subscription with the OpenAI Responses API.")
