<#import "template.ftl" as layout>
<@layout.registrationLayout displayMessage=!messagesPerField.existsError('username','password') displayInfo=realm.password && realm.registrationAllowed && !(registrationDisabled!false); section>
    <#if section = "header">
        <div class="shipper-brand" aria-label="The Shipper">
            <img class="shipper-logo" src="${url.resourcesPath}/img/shipper-logo.svg" alt="The Shipper logo" />
            <div><strong>The Shipper</strong><span>Every shipment starts with trust.</span></div>
        </div>
    <#elseif section = "form">
        <div class="shipper-intro"><h1>Welcome aboard</h1><p>Sign in to manage your logistics workspace.</p></div>
        <div id="kc-form">
            <div id="kc-form-wrapper">
                <#if realm.password>
                    <form id="kc-form-login" onsubmit="login.disabled = true; return true;" action="${url.loginAction}" method="post">
                        <#if !(usernameHidden!false)>
                            <div class="shipper-field">
                                <label for="username">${msg('usernameOrEmail')}</label>
                                <input tabindex="1" id="username" name="username" value="${(login.username!'')}" type="text" autocomplete="username" autofocus aria-invalid="<#if messagesPerField.existsError('username','password')>true<#else>false</#if>" />
                            </div>
                        </#if>
                        <div class="shipper-field">
                            <label for="password">${msg('password')}</label>
                            <input tabindex="2" id="password" name="password" type="password" autocomplete="current-password" aria-invalid="<#if messagesPerField.existsError('username','password')>true<#else>false</#if>" />
                        </div>
                        <#if messagesPerField.existsError('username','password')>
                            <div class="shipper-error" role="alert">${kcSanitize(messagesPerField.getFirstError('username','password'))?no_esc}</div>
                        </#if>
                        <div class="shipper-options">
                            <#if realm.rememberMe && !(usernameHidden!false)>
                                <label class="shipper-remember"><input tabindex="3" id="rememberMe" name="rememberMe" type="checkbox" <#if login.rememberMe??>checked</#if> /> ${msg('rememberMe')}</label>
                            </#if>
                            <#if realm.resetPasswordAllowed><a tabindex="4" href="${url.loginResetCredentialsUrl}">${msg('doForgotPassword')}</a></#if>
                        </div>
                        <input type="hidden" id="id-hidden-input" name="credentialId" <#if auth.selectedCredential??>value="${auth.selectedCredential}"</#if> />
                        <button tabindex="5" class="shipper-submit" name="login" id="kc-login" type="submit">${msg('doLogIn')}</button>
                    </form>
                </#if>
            </div>
        </div>
    <#elseif section = "info">
        <#if realm.password && realm.registrationAllowed && !(registrationDisabled!false)>
            <div class="shipper-register">${msg('noAccount')} <a href="${url.registrationUrl}">${msg('doRegister')}</a></div>
        </#if>
    <#elseif section = "socialProviders">
        <#if realm.password && social?? && social.providers?has_content>
            <div class="shipper-social"><p>${msg('identity-provider-login-label')}</p><ul>
                <#list social.providers as p><li><a id="social-${p.alias}" href="${p.loginUrl}">${p.displayName}</a></li></#list>
            </ul></div>
        </#if>
    </#if>
</@layout.registrationLayout>
