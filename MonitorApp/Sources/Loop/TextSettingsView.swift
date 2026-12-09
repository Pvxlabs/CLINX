import SwiftUI

struct TextSettingsView: View {
    private var preferences = TypographyPreferences()

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            LinearSettingsSection("字体") {
                LinearSettingsRow(title: "字体族") {
                    Menu {
                        ForEach(TextFontFamily.allCases) { family in
                            Button(family.label) {
                                preferences.family = family
                            }
                        }
                    } label: {
                        LinearMenuLabel(title: preferences.family.label)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }

                LinearSettingsDivider(inset: 16)

                LinearSettingsRow(title: "字重") {
                    Menu {
                        ForEach(TextFontWeight.allCases) { weight in
                            Button(weight.label) {
                                preferences.weight = weight
                            }
                        }
                    } label: {
                        LinearMenuLabel(title: preferences.weight.label)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                }
            }

            LinearSettingsSection("字号与行距") {
                LinearSettingsRow(title: "界面字号") {
                    LinearStepperControl(value: preferences.$interfaceSize, range: 10...18)
                }
                LinearSettingsDivider(inset: 16)
                LinearSettingsRow(title: "正文字号") {
                    LinearStepperControl(value: preferences.$contentSize, range: 12...24)
                }
                LinearSettingsDivider(inset: 16)
                LinearSettingsRow(title: "代码字号") {
                    LinearStepperControl(value: preferences.$codeSize, range: 10...20)
                }
                LinearSettingsDivider(inset: 16)
                LinearSettingsRow(title: "正文行距") {
                    LinearStepperControl(value: preferences.$lineSpacing, range: 0...10)
                }
            }
        }
    }
}

