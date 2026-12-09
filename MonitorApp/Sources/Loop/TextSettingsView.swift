import SwiftUI

struct TextSettingsView: View {
    private var preferences = TypographyPreferences()

    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            LinearSettingsSection("字体") {
                LinearSettingsRow(title: "字体族", icon: "textformat") {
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

                LinearSettingsDivider(inset: 54)

                LinearSettingsRow(title: "字重", icon: "bold") {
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
                LinearSettingsRow(title: "界面字号", icon: "textformat.size") {
                    LinearStepperControl(value: preferences.$interfaceSize, range: 10...18)
                }
                LinearSettingsDivider(inset: 54)
                LinearSettingsRow(title: "正文字号", icon: "doc.plaintext") {
                    LinearStepperControl(value: preferences.$contentSize, range: 12...24)
                }
                LinearSettingsDivider(inset: 54)
                LinearSettingsRow(title: "代码字号", icon: "chevron.left.forwardslash.chevron.right") {
                    LinearStepperControl(value: preferences.$codeSize, range: 10...20)
                }
                LinearSettingsDivider(inset: 54)
                LinearSettingsRow(title: "正文行距", icon: "text.alignleft") {
                    LinearStepperControl(value: preferences.$lineSpacing, range: 0...10)
                }
            }
        }
    }
}
