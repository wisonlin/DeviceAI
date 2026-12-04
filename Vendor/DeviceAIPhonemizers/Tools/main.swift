import Foundation
import DeviceAIPhonemizers

let arguments = Array(CommandLine.arguments.dropFirst())
guard arguments.count == 2 else { fatalError("usage: tts-phonemes zh|en text") }
let phonemizer = try LocalPhonemizer()
let phonemes = try phonemizer.phonemize(arguments[1], mandarin: arguments[0] == "zh")
let data = try JSONEncoder().encode(phonemes)
FileHandle.standardOutput.write(data)
