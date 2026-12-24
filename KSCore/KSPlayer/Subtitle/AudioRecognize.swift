// Vendored from KSPlayer 2.3.4 (https://github.com/kingslay/KSPlayer, GPL-3.0). Modified for NPTV (GPL-3.0):
// access control made internal, FFmpeg imports implementation-only, FFmpeg 9 compatibility (see lines marked NPTV:).
//
//  AudioRecognize.swift
//  KSPlayer
//
//  Created by kintan on 2023/9/23.
//

import Foundation

protocol AudioRecognize: SubtitleInfo {
    func append(frame: AudioFrame)
}
