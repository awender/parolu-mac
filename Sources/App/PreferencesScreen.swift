import SwiftUI

struct PreferencesScreen: View {
    @ObservedObject var model: AppModel

    var body: some View {
        Form {
            Section("Vera") {
                VStack(alignment: .leading) {
                    Text("Rapideco · \(model.preferences.speech.rate.formatted(.number.precision(.fractionLength(2))))×")
                    Slider(value: $model.preferences.speech.rate, in: 0.5...2, step: 0.05).accessibilityLabel("Rapideco")
                }
                VStack(alignment: .leading) {
                    Text("Laŭteco · \(model.preferences.speech.volume.formatted(.percent))")
                    Slider(value: $model.preferences.speech.volume, in: 0...1, step: 0.05).accessibilityLabel("Laŭteco")
                }
                Stepper("Fraza paŭzo · \(model.preferences.speech.sentencePause) ms", value: $model.preferences.speech.sentencePause, in: 0...2000, step: 50)
                Stepper("Alinea paŭzo · \(model.preferences.speech.paragraphPause) ms", value: $model.preferences.speech.paragraphPause, in: 0...3000, step: 100)
                Toggle("Konverti x-sistemon", isOn: $model.preferences.speech.convertXSystem)
                Button("Aŭskulti specimenon", action: model.preview)
                Button("Ĉesigi", action: model.playback.stop)
                Button("Restarigi la voĉagordojn") { model.preferences.speech = SpeechSettings() }
            }
            Section("Fasado") {
                Toggle("Show tooltips", isOn: $model.preferences.showTooltips)
                Picker("Legopaŝo", selection: $model.preferences.step) {
                    ForEach(ReadingStep.allCases) { Text($0.label).tag($0) }
                }
            }
            #if os(macOS)
            Section("Fona legado") {
                Toggle("Legi elekton el alia aplikaĵo", isOn: $model.preferences.hotkeyEnabled)
                Picker("Control + Shift", selection: $model.preferences.hotkey) {
                    ForEach("ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init), id: \.self) { Text($0).tag($0) }
                }.disabled(!model.preferences.hotkeyEnabled)
                Button("Permesi alireblecon") { ReadingShortcut.requestAccess() }
            }
            #endif
        }
        .formStyle(.grouped)
    }
}

struct InformationScreen: View {
    let about: Bool
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if about {
                    HStack(spacing: 16) {
                        Image("Parolu").resizable().scaledToFit().frame(width: 76, height: 76).accessibilityHidden(true)
                        VStack(alignment: .leading) {
                            Text("Parolu!").font(.largeTitle.weight(.semibold))
                            Text("Versio \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")")
                        }
                    }
                    Text("Esperanta dokumentlegilo, biblioteko kaj sonlibro-kreilo kun la senreta neŭra voĉo Vera.")
                    Link("Retejo de ILEI", destination: URL(string: "https://ilei.hu/")!)
                    Link("Kontakti la programiston", destination: URL(string: "mailto:awshsea@gmail.com")!)
                    Link("Elŝutoj kaj permesiloj", destination: URL(string: "https://github.com/awender/parolu-mac-releases/releases/latest")!)
                    Text("© \(Calendar.current.component(.year, from: Date())) awshsea")
                        .font(.footnote).foregroundStyle(.secondary)
                } else {
                    help("Legilo", "Malfermu dokumenton, aŭ kreu propran tekston. Elektu vorton aŭ tekstoparton por eklegi de tie. Uzu la sagojn kaj la paŝelektilon por salti inter frazoj, alineoj kaj sekcioj. En PDF vi povas iri al fizika paĝo.")
                    help("Biblioteko kaj legosignoj", "Importitaj dokumentoj estas nurlegeblaj. Parolu! memoras vian pozicion. Vi povas serĉi laŭ titolo aŭ aŭtoro, marki tekstopozicion kaj malfermi lastatempajn legaĵojn. Forigo el la biblioteko konservas la originan dosieron.")
                    help("Klasikaj verkoj", "La verkoj de la enkonstruita kolekto legeblas sen interreto. Iliaj legosignoj kaj pozicioj konserviĝas.")
                    help("Sonlibroj", "Elektu kaj ordigu ĉapitrojn, agordu WAV aŭ MP3, kaj elektu eligan dosierujon. Post interrompo ripetu la saman taskon por reuzi validajn ĉapitrojn.")
                    help("Vera", "Agordu rapidecon, laŭtecon, frazajn kaj alineajn paŭzojn. La x-sistemo povas esti konvertata dum la elparolo.")
                    #if os(macOS)
                    help("Fona legado en macOS", "Donu al Parolu! la permeson pri alirebleco. Elektu tekston en alia aplikaĵo kaj premu la agorditan kombinon Control + Shift + litero.")
                    #endif
                }
            }.frame(maxWidth: 670, alignment: .leading).padding(22)
        }
    }

    private func help(_ title: String, _ details: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            Text(details).fixedSize(horizontal: false, vertical: true)
        }
    }
}
