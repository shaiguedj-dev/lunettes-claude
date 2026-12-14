# Lunettes Claude

Une app iPhone : tu appuies sur un bouton (à l'écran, ou le bouton Action / « toucher le dos » de l'iPhone), tes Ray-Ban Meta prennent une photo, Claude la regarde et te répond à voix haute dans les lunettes. Ensuite tu peux poser d'autres questions sur la même photo, à la voix ou au clavier.

## Ce qu'il te faut

- Tes Ray-Ban Meta, appairées dans l'app **Meta AI** sur ton iPhone.
- Un **PC Windows** (pour installer l'app avec Sideloadly, gratuit).
- Ton **identifiant Apple** habituel (gratuit, pas besoin du compte développeur à 99 €).
- Une **clé API Claude** : console.anthropic.com > Billing (acheter au moins 5 $ de crédit) > API Keys > Create Key. Compter environ 1 centime par photo avec Opus 5.5, beaucoup moins avec Haiku 5.5.

## Installation

1. **Mode développeur Meta** : app Meta AI > Réglages > tes lunettes > Mode développeur (le réactiver après une mise à jour des lunettes).
2. **Télécharger l'app** : le fichier `LunettesClaude.ipa` (lien donné dans la conversation).
3. **Sideloadly** (sideloadly.io) sur le PC, avec iTunes et iCloud *version site Apple* (pas Microsoft Store). Brancher l'iPhone en USB, glisser le `.ipa`, entrer ton identifiant Apple, Start.
4. Sur l'iPhone : Réglages > Général > VPN et gestion de l'appareil > faire confiance à ton identifiant. Et Réglages > Confidentialité et sécurité > Mode développeur > activer (redémarrage).
5. Ouvrir **Lunettes Claude** > roue dentée > coller la clé API.
6. Appuyer sur **Connecter mes lunettes** : l'app Meta AI s'ouvre, accepter, revenir.
7. Appuyer sur **Photo pour Claude**. La première fois, Meta AI demande aussi l'accès à la caméra.

Avec un identifiant Apple gratuit, l'app expire au bout de **7 jours** : relancer Sideloadly (étape 3) pour la renouveler, sans perdre les réglages.

## Le bouton du téléphone

- iPhone 15 Pro et plus récent : Réglages > Bouton Action > Raccourci > « Photo pour Claude ».
- Autres iPhone : Réglages > Accessibilité > Toucher > Toucher le dos > Toucher deux fois > « Photo pour Claude ».
- Ou à la voix : « Dis Siri, photo pour Lunettes Claude ».

## Pour le développeur

- Projet généré par XcodeGen (`project.yml`), SwiftUI, Meta Wearables Device Access Toolkit 1.1.1 en mode développeur (pas d'identifiants Meta).
- `.github/workflows/build-ipa.yml` compile un `.ipa` non signé sur un runner macOS GitHub et le publie dans la release `latest`.
- Appels à l'API Claude en HTTPS direct (`ClaudeClient.swift`), modèle `claude-opus-5-5` par défaut, effort `low` pour des réponses rapides.
