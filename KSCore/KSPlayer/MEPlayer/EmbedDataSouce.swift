// Vendored from KSPlayer 2.3.4 (https://github.com/kingslay/KSPlayer, GPL-3.0). Modified for NPTV (GPL-3.0):
// access control made internal, FFmpeg imports implementation-only, FFmpeg 9 compatibility (see lines marked NPTV:).
//
//  EmbedDataSouce.swift
//  KSPlayer-7de52535
//
//  Created by kintan on 2018/8/7.
//
import Foundation
@_implementationOnly import Libavcodec
@_implementationOnly import Libavutil
extension FFmpegAssetTrack: SubtitleInfo {
    var subtitleID: String {
        String(trackID)
    }
}

extension FFmpegAssetTrack: KSSubtitleProtocol {
    func search(for time: TimeInterval) -> [SubtitlePart] {
        subtitle?.outputRenderQueue.search { item -> Bool in
            item.part == time
        }.map(\.part) ?? []
    }
}

extension KSMEPlayer: SubtitleDataSouce {
    var infos: [any SubtitleInfo] {
        tracks(mediaType: .subtitle).compactMap { $0 as? (any SubtitleInfo) }
    }
}
