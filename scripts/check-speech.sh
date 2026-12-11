#!/bin/zsh
set -eu
cd "${0:A:h:h}"
mkdir -p .build/module-cache
xcrun swiftc -module-cache-path .build/module-cache -parse-as-library \
  Sources/LyricGlass/Speech/{CloudAccount,Library,Shortcuts,Session,Microphone,SpeechReadyTone,Gemini,Doubao,OpenAIDraft,OpenAITranscription,InsertionTarget,Sync}.swift \
  Tests/SpeechChecks/Checks.swift -o .build/workbench-speech-check
.build/workbench-speech-check
