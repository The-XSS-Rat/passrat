// Checks what PassRat makes with a WebAuthn library that websites use:
// PASSRAT_PASSKEY_OUT=out.json swift test --filter PasskeyTests, then LIB=/path/to/@simplewebauthn/server node Tests/passkeys/verify.mjs out.json
import { readFileSync } from 'node:fs';
import { createRequire } from 'node:module';
const { verifyRegistrationResponse, verifyAuthenticationResponse } = createRequire(import.meta.url)(process.env.LIB);
const { made, used } = JSON.parse(readFileSync(process.argv[2]));
const place = { expectedOrigin: 'https://login.example.com', expectedRPID: 'example.com', requireUserVerification: true };
const shell = (id, response) => ({ id, rawId: id, type: 'public-key', clientExtensionResults: {}, response });
const one = await verifyRegistrationResponse({ ...place, expectedChallenge: 'bWFkZS11cC1jaGFsbGVuZ2U', response: shell(made.credential, { clientDataJSON: made.clientData, attestationObject: made.attestation }) });
console.log('registration', one.verified, one.registrationInfo.credentialDeviceType);
const two = await verifyAuthenticationResponse({ ...place, expectedChallenge: 'YW5vdGhlcg', credential: one.registrationInfo.credential,
  response: shell(used.credential, { clientDataJSON: used.clientData, authenticatorData: used.authenticatorData, signature: used.signature, userHandle: used.account }) });
console.log('sign-in', two.verified);
if (!one.verified || !two.verified) process.exit(1);
