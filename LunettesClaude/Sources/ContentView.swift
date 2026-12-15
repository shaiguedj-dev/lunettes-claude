import SwiftUI

struct ContentView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var glasses: GlassesController
  @EnvironmentObject var voice: VoiceIO
  @State private var typedQuestion = ""
  @State private var showSettings = false

  var body: some View {
    NavigationStack {
      ScrollView {
        VStack(spacing: 20) {
          if !glasses.isRegistered {
            connectCard
          }

          Button {
            Task { await model.photoAndAsk() }
          } label: {
            VStack(spacing: 10) {
              Image(systemName: "eyeglasses").font(.system(size: 54))
              Text("Photo pour Claude").font(.title2.bold())
            }
            .frame(maxWidth: .infinity, minHeight: 180)
          }
          .buttonStyle(.borderedProminent)
          .tint(Color(red: 0.85, green: 0.47, blue: 0.34))
          .disabled(model.isBusy || !glasses.isRegistered)

          if glasses.isRegistered && model.handsFree {
            buttonCard
          }

          statusView

          if let photo = model.lastPhoto {
            Image(uiImage: photo)
              .resizable()
              .scaledToFit()
              .clipShape(RoundedRectangle(cornerRadius: 12))
          }

          ForEach(Array(model.conversation.enumerated()), id: \.offset) { _, turn in
            VStack(alignment: .leading, spacing: 6) {
              Text(turn.question).font(.subheadline).foregroundStyle(.secondary)
              Text(turn.answer)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
          }

          if !model.conversation.isEmpty {
            questionBar
          }
        }
        .padding()
      }
      .navigationTitle("Lunettes Claude")
      .toolbar {
        Button { showSettings = true } label: { Image(systemName: "gearshape") }
      }
      .sheet(isPresented: $showSettings) { SettingsView() }
    }
  }

  private var connectCard: some View {
    VStack(alignment: .leading, spacing: 10) {
      Text("Première fois ?").font(.headline)
      Text("1. Dans l'app Meta AI, active le mode développeur de tes lunettes.\n2. Appuie ci-dessous : l'app Meta AI s'ouvre, accepte, puis reviens ici.")
        .font(.subheadline)
      Button("Connecter mes lunettes") { Task { await model.connectGlasses() } }
        .buttonStyle(.bordered)
    }
    .padding()
    .background(.yellow.opacity(0.15), in: RoundedRectangle(cornerRadius: 12))
  }

  private var buttonCard: some View {
    HStack(spacing: 12) {
      Image(systemName: glasses.buttonReady ? "checkmark.circle.fill" : "hourglass")
        .font(.title2)
        .foregroundStyle(glasses.buttonReady ? .green : .orange)
      VStack(alignment: .leading, spacing: 2) {
        Text("Bouton photo des lunettes").font(.headline)
        Text(glasses.buttonStatus).font(.subheadline).foregroundStyle(.secondary)
      }
      Spacer()
      if !glasses.buttonReady {
        Button("Réessayer") { Task { await model.applyHandsFree() } }
          .buttonStyle(.bordered)
      }
    }
    .padding()
    .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 12))
  }

  @ViewBuilder private var statusView: some View {
    switch model.status {
    case .idle:
      Text(glasses.hasActiveDevice ? "Lunettes prêtes" : "Mets tes lunettes et connecte-les à l'app Meta AI")
        .font(.footnote).foregroundStyle(.secondary)
    case .takingPhoto:
      Label("Photo en cours…", systemImage: "camera").font(.headline)
    case .thinking:
      HStack { ProgressView(); Text("Claude réfléchit…") }.font(.headline)
    case .listening:
      VStack {
        Label("Je t'écoute… appuie sur le micro quand tu as fini", systemImage: "waveform").font(.headline)
        Text(voice.partialTranscript).italic()
      }
    case .error(let message):
      Text(message).foregroundStyle(.red).font(.subheadline)
    }
  }

  private var questionBar: some View {
    HStack {
      TextField("Une question sur la photo ?", text: $typedQuestion)
        .textFieldStyle(.roundedBorder)
        .onSubmit(sendTyped)
      Button(action: sendTyped) { Image(systemName: "paperplane.fill") }
        .disabled(typedQuestion.isEmpty || model.isBusy)
      Button {
        Task { await model.toggleListening() }
      } label: {
        Image(systemName: voice.isListening ? "stop.circle.fill" : "mic.circle.fill")
          .font(.title)
      }
      .disabled(model.isBusy)
    }
  }

  private func sendTyped() {
    let text = typedQuestion
    typedQuestion = ""
    Task { await model.ask(text) }
  }
}

struct SettingsView: View {
  @EnvironmentObject var model: AppModel
  @EnvironmentObject var glasses: GlassesController
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section("Clé API Claude") {
          SecureField("sk-ant-…", text: $model.apiKey)
          Text("À créer sur console.anthropic.com > API Keys. Elle reste dans le trousseau de ton iPhone.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        Section("Modèle") {
          Picker("Modèle", selection: $model.model) {
            Text("Opus 5.5 (meilleur, ~1 ct/photo)").tag("claude-opus-5-5")
            Text("Haiku 5.5 (très économique)").tag("claude-haiku-5-5")
          }
          .pickerStyle(.inline)
        }
        Section("Mains libres") {
          Toggle("Utiliser le bouton photo des lunettes", isOn: $model.handsFree)
          Text("Un appui court sur le bouton photo des lunettes prend la photo et l'envoie à Claude, téléphone dans la poche. Ça marche aussi écran verrouillé, téléphone dans la poche, tant que l'app n'est pas fermée en la balayant vers le haut.")
            .font(.footnote).foregroundStyle(.secondary)
        }
        Section("Comportement") {
          TextField("Première question", text: $model.firstQuestion, axis: .vertical)
          Button("Remettre la question par défaut") { model.firstQuestion = AppModel.defaultQuestion }
          Toggle("Écouter ma question après chaque réponse", isOn: $model.listenAfterAnswer)
        }
        Section("Diagnostic") {
          LabeledContent("Enregistrement", value: glasses.registrationText)
          LabeledContent("Identifiant de l'app", value: Bundle.main.bundleIdentifier ?? "?")
          LabeledContent("Équipe de signature", value: GlassesController.signingTeamID)
          LabeledContent("TeamID déclaré", value: GlassesController.plistTeamID)
          LabeledContent("Lunettes connues", value: "\(glasses.deviceCount)")
          LabeledContent("Lunettes actives", value: glasses.hasActiveDevice ? "oui" : "non")
          LabeledContent("Bouton des lunettes", value: glasses.buttonStatus)
          Button("Reconnecter mes lunettes") { Task { await model.connectGlasses() } }
          Button("Déconnecter (pour recommencer)", role: .destructive) { Task { await glasses.disconnect() } }
          ForEach(glasses.log, id: \.self) { line in
            Text(line).font(.caption.monospaced()).textSelection(.enabled)
          }
        }
        Section("Autre option : bouton du téléphone") {
          Text("Réglages iPhone > Bouton Action > Raccourci > « Photo pour Claude ». Sans bouton Action : Réglages > Accessibilité > Toucher > Toucher le dos.")
            .font(.footnote)
        }
      }
      .navigationTitle("Réglages")
      .toolbar { Button("OK") { dismiss() } }
    }
  }
}
