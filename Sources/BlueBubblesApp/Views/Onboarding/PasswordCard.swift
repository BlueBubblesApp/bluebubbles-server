//  PasswordCard
//  The password step's one card: the password every client signs in with.
//
//  Has no Save button. Its state belongs to `OnboardingSession`, which writes it when
//  Continue is pressed; see `savePassword`. A card that saved for itself could be walked straight
//  past, and was.
//
//  Not the generated `SettingRow`, deliberately: that row commits on focus loss, and the
//  Continue button both blurs the field and reads the result, which is a race. The gate on
//  this step is the one place in the app that must be certain a password exists.
//
//  **An existing password is kept, not re-asked.** The field stays empty either way (it is
//  never read back), so "there is already one" has to be stated, or the step is indistinguishable
//  from a fresh install: a person who had just adopted an Electron install was shown a blank
//  Password field, concluded the migration had lost it, and would have replaced a working
//  password with a new one and disconnected every client they had already paired.

import BBSettings
import BlueBubblesAppCore
import SwiftUI

struct PasswordCard: View {

  @Binding var password: String
  /// Why the password is unacceptable. Empty string means "nothing typed yet", which is
  /// still unacceptable but should not be shouted at someone who has not started.
  let rejection: String?
  let saveError: String?
  /// Whether the store already holds a password: a re-run of setup, or a migrated Electron
  /// install. Owned by `OnboardingView`, because the gate and the save both turn on it.
  var hasStoredPassword = false

  @FocusState private var focus: String?
  @State private var didCopy = false

  var body: some View {
    ContentCard {
      VStack(alignment: .leading, spacing: 14) {
        let helpText =
          hasStoredPassword
          ? "This server already has one, and it is kept unless you type a new one here."
          : "Choose something long. Generate one if you would rather not think of one."
        SettingsRow(
          title: "Password",
          help: helpText,
          controlLabeling: .selfLabeled
        ) {
          // `SecretField`, the control the settings row uses, for the reason it has a
          // reveal: a generated password nobody can read is one nobody can type into their
          // phone, and a plain `SecureField` offers no way to see it. Generate shows what it
          // made.
          //
          // `.absent` whatever is stored: the stored password is never read back here (see
          // the `.task`), so the eye only ever shows what is in the field, which is the
          // person's own text or the one just generated.
          SecretField(
            presence: SecretFieldState(
              presence: .absent, isLoaded: false,
              // The prompt carries the state, because the field cannot: an empty field
              // means either "nothing set" or "set, and not shown".
              fallback: hasStoredPassword ? "Unchanged" : ""),
            fieldLabel: "Password",
            fieldHint: helpText,
            text: $password,
            focus: $focus,
            focusKey: "password",
            onSubmit: {},
            reveal: { !password.isEmpty },
            // The person's own text, and nothing was read to be forgotten.
            forget: {},
            generator: .onboardingPassword(
              hasStoredPassword: hasStoredPassword, make: { PasswordPolicy.generate() })
          ) {
            // Copy beside the field, because the next thing anyone does with a generated
            // password is put it into a client.
            Button {
              Pasteboard.copySecret(password)
              didCopy = true
            } label: {
              Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                // Gray while there is nothing to copy: an explicit style overrides the
                // dimming `.disabled` would give it, and a blue icon reads as pressable.
                .foregroundStyle(
                  didCopy
                    ? StatusTone.good.tint : password.isEmpty ? Color.secondary : Color.accentColor)
            }
            .buttonStyle(.borderless)
            .disabled(password.isEmpty)
            .help("Copy the password")
            .accessibilityLabel("Copy password")
            .clearsCopiedTick($didCopy)
            .onChange(of: password) { didCopy = false }
          }
        }

        // Directly under the field it judges.
        //
        // Required, and said so before the Continue button is discovered to be dead. An
        // empty password is not "no authentication": the server refuses every request
        // with a misconfiguration error, which reads like a bug rather than a missing step.
        if let rejection {
          SettingsFootnote(
            text: rejection.isEmpty
              ? "A password is required. Without one the server rejects every client."
              : rejection,
            symbol: "exclamationmark.triangle.fill",
            tone: rejection.isEmpty ? .informational : .problem
          )
        } else if hasStoredPassword, password.isEmpty {
          // NOT "Strong enough.", which is a verdict on something this card has not seen.
          // The stored password is never read back, so nothing here can judge it; what can
          // be said, and is the thing the person needs, is that it is still there.
          SettingsFootnote(
            text: "A password is already set. Leave this blank to keep it.",
            symbol: "checkmark.circle.fill"
          )
        } else {
          SettingsFootnote(text: "Strong enough.", symbol: "checkmark.circle.fill")
        }

        if let saveError {
          ErrorLine(saveError)
        }
      }
    }
    // Reads nothing. The password is never read back at all; whether one EXISTS is
    // `OnboardingSession.hasStoredPassword`.
  }
}
