# iOS data roaming

iOS does not expose a public API that lets Rinkx enable Data Roaming. Rinkx
therefore treats this as a manual user setting.

When the user enables number parking on iOS, the app shows these steps:

1. Open **Settings**.
2. Choose **Cellular**.
3. Select the SIM used by the parked number.
4. Turn on **Data Roaming**.
5. Return to Rinkx and confirm **I've turned it on**.

After confirmation, Rinkx submits the parking request. It does not invoke the
Android-only CMCC one-click verification channel, open a private Settings URL,
or claim that the setting was changed automatically.

Android retains the existing carrier verification flow for untrusted devices.
