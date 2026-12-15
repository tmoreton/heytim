# HeyTim sign-in rollout

The production firewall and the application backend have separate deployments. A successful firewall deployment does not enable the sign-in gateway or passkeys.

## Firewall

Run the **Deploy HeyTim sign-in protection** workflow on the reviewed main revision. Its CloudFormation stack checks the pool, app clients, notification topic and firewall association. The workflow then checks both alarm actions. In the initial configuration it leaves the existing app client and sessions unchanged.

AWS WAF estimates rates over one minute. The rules target 10 interactive starts and 20 challenge responses per IP, then 90 responses across the beta after IP filtering. A distributed spike can briefly affect unrelated users. Session refresh stays outside the interactive-start rule. The alarms cover any WAF block and 10 failed Cognito sign-in requests per minute. They notify the existing service alarm topic on transition into alarm. They do not report each request or gateway rejection. Confirm receipt separately in a controlled notification test.

## Transition

1. Validate the application in a separate test environment before updating production. Leave `signInPolicy.mode` at `transition` and `passkeysEnabled` off. Deploy the backend through its normal review process. Verify the existing user pool and public client are updated in place.
2. Regenerate the Apple outputs and publish the reviewed matching backend outputs. Redeploy the firewall before distributing updated builds. It should scope direct throttling to the public client and monitor both clients. Check both audiences on the API authorizer.
3. Verify invitation, sign-in, retry, expiry, sign-out, token renewal and a previously signed-in installation on both platforms. Run `./scripts/apple-app.sh build` and `./scripts/apple-app.sh verify`. Test on signed devices. Monitor errors and release gradually.

The gateway allows three send reservations per normalized email address in a rolling 15 minutes with a 30-second cooldown. It allows five submissions per challenge and ten per address in 15 minutes. Reservations precede Cognito calls, so unsuccessful attempts also count. Passkeys have a separate verification budget. Requests use the source IP supplied by API Gateway. The Cognito delivery trigger applies an additional shared budget when that trigger fires. Old builds still contact Cognito directly during transition. The gateway limits apply only to calls through the gateway.

Run `npm --prefix services/API run test:auth-shield` and `npm --prefix services/API run test:auth-gateway`. Set `HEYTIM_DYNAMODB_LOCAL_PORT` to an isolated local DynamoDB emulator port to include the concurrent reservation suite. Keep credentials, OTPs, raw sessions and identifiers out of logs.

## Passkeys and final cutover

Publish the domain association and verify the Apple CDN serves the signed application's identifier for web credentials on heytim.ai. Enable passkeys in a test environment first. Verify enrollment, cancellation and sign-in on both iPhone and Mac, including use after an email throttle. The setting enables Cognito WebAuthn, gateway requests and the next build's UI together. Email sign-in remains available.

Keep the transition defaults covered by the deployment tests. Change those expectations only in a reviewed rollout. After supported builds use the gateway, switch to `enforced`, refresh the outputs and immediately redeploy the firewall. Confirm the public client supports only refresh and direct registration operations are blocked. Verify new and existing sessions separately. Older builds will then need an update to sign in again.

To restore compatibility, revert to transition mode, deploy the backend and matching firewall configuration, and verify direct sign-in again. Retain both clients, the gateway and both JWT audiences while issued refresh tokens remain valid. For a firewall rule regression, deploy a reviewed correction through the standalone workflow. Preserve the pool, client identifiers and stored data.
