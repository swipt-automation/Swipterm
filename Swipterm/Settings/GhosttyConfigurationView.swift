import Perception
import SwiftUI

struct GhosttyConfigurationView: View {
    let settings: AppSettings

    @Environment(\.appServices) private var services
    @State private var lightPickerTheme: String?
    @State private var darkPickerTheme: String?
    @State private var alert: AlertState?

    var body: some View {
        WithPerceptionTracking {
            Form {
                schemeSection(
                    "Light Configuration",
                    scheme: .light,
                    currentTheme: settings.lightTheme,
                    pickerTheme: $lightPickerTheme,
                    defaultTheme: AppSettings.defaultLightTheme
                )
                schemeSection(
                    "Dark Configuration",
                    scheme: .dark,
                    currentTheme: settings.darkTheme,
                    pickerTheme: $darkPickerTheme,
                    defaultTheme: AppSettings.defaultDarkTheme
                )
                Section("Font Configuration") {
                    NavigationLink {
                        FontPickerView()
                    } label: {
                        LabeledContentCompat("Font") {
                            if settings.fontFamily.isEmpty {
                                Text("Follow Theme")
                            } else {
                                Text(settings.fontFamily)
                            }
                        }
                    }
                    Stepper(
                        value: Binding {
                            settings.fontSize
                        } set: { newSize in
                            setFontSize(newSize)
                        },
                        in: 8 ... 32,
                        step: 1
                    ) {
                        LabeledContentCompat("Size") {
                            Text(Int(settings.fontSize), format: .number)
                                .monospacedDigit()
                        }
                    }
                }
            }
            .navigationTitle("Ghostty Configuration")
            .navigationBarTitleDisplayMode(.inline)
            .alert($alert)
        }
    }

    private func schemeSection(
        _ header: LocalizedStringKey,
        scheme: ThemePickerView.Scheme,
        currentTheme: String,
        pickerTheme: Binding<String?>,
        defaultTheme: String
    ) -> some View {
        let isCustom = currentTheme.isEmpty
        return Section(header) {
            NavigationLink {
                ThemePickerView(scheme: scheme)
            } label: {
                LabeledContentCompat("Theme", value: isCustom ? pickerTheme.wrappedValue ?? defaultTheme : currentTheme)
            }
            .disabled(isCustom)
            Toggle("Custom Configuration", isOn: Binding {
                isCustom
            } set: { enabled in
                let nextTheme: String
                if enabled {
                    pickerTheme.wrappedValue = currentTheme
                    nextTheme = "custom"
                } else {
                    nextTheme = pickerTheme.wrappedValue ?? defaultTheme
                }
                setTheme(nextTheme, scheme: scheme)
            })
            if isCustom {
                NavigationLink("Edit Custom Configuration") {
                    EditGhosttyConfigView(scheme: scheme, settings: settings)
                }
            }
        }
    }

    private func setTheme(_ selection: String, scheme: ThemePickerView.Scheme) {
        Task {
            do {
                _ = try await services.perform(
                    ThemeSetOperation.self,
                    input: .init(
                        selection: selection,
                        applyLight: scheme == .light,
                        applyDark: scheme == .dark
                    )
                )
            } catch {
                alert = AlertState(String(localized: "Ghostty Configuration"), errorMessage: error.diagnosticMessage)
            }
        }
    }

    private func setFontSize(_ size: Double) {
        Task {
            do {
                _ = try await services.perform(
                    FontSizeOperation.self,
                    input: .init(size: size)
                )
            } catch {
                alert = AlertState(String(localized: "Couldn’t Update Fonts"), errorMessage: error.diagnosticMessage)
            }
        }
    }
}
