//
//  AboutView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

struct AboutView: View {
    @State private var showPrivateAccess = false

    private var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? ""
    }
    
    var body: some View {
        List {
            Section {
                SeiunHeader()
                    .padding(.vertical, 6)
                HStack {
                    Text("Version")
                    Spacer()
                    Text("\(version)")
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Button {
                    showPrivateAccess = true
                } label: {
                    SettingsLabel("Private access", systemImage: "key", disclosure: true)
                }
                .accessibilityIdentifier("about-private-access")
                NavigationLink {
                    PrivacyPolicyView()
                } label: {
                    SettingsLabel("Privacy Policy", systemImage: "hand.raised")
                }
            }

            Section("Credits") {
                Text("Thanks to Manh-Hao Steffen Pham (Manhhao), the original author of Hoshi Reader.")
                    .accessibilityIdentifier("credits-hoshi")
                Text(verbatim: "Thanks to Ioana-Maria Tamas for the drawing in the test video and app. Test video and test manga made by Dragos Ristache. Audio by @voiceover_miho on fiverr.")
                    .accessibilityIdentifier("credits-samples")
            }

            Section("License") {
                LicenseRow(
                    name: "Seiun",
                    license: "GPLv3",
                    url: "https://github.com/MKLOL/Seiun-iOS",
                    text: "Seiun is free software: you may use, study, share and change it under the GNU General Public License, version 3. It comes without any warranty. It is a fork of Hoshi Reader."
                )
                NavigationLink("GNU General Public License v3") { LicenseTextView(file: "GPL-3.0") }
                NavigationLink("GNU Lesser General Public License v2.1") { LicenseTextView(file: "LGPL-2.1") }
            }

            Section("Acknowledgements") {
                LicenseRow(
                    name: "Hoshi Reader",
                    license: "GPLv3 or later",
                    text: "Original iOS reader by Manh-Hao Steffen Pham."
                )
                LicenseRow(
                    name: "AEXML (EPUBKit)",
                    license: "MIT",
                    url: "https://github.com/tadija/AEXML",
                    text: mitLicense(copyright: "Copyright (c) 2014-2024 Marko Tadić (https://markotadic.com)")
                )
                LicenseRow(
                    name: "ZipArchive (EPUBKit)",
                    license: "MIT",
                    url: "https://github.com/ZipArchive/ZipArchive",
                    text: mitLicense(copyright: "Copyright (c) 2013-2021, ZipArchive, https://github.com/ZipArchive")
                )
                LicenseRow(
                    name: "libdeflate (hoshidicts)",
                    license: "MIT",
                    url: "https://github.com/ebiggers/libdeflate",
                    text: mitLicense(copyright: "Copyright 2016 Eric Biggers\nCopyright 2024 Google LLC")
                )
                LicenseRow(
                    name: "utfcpp (hoshidicts)",
                    license: "BSL-1.0",
                    url: "https://github.com/nemtrif/utfcpp",
                    text: boostLicense
                )
                LicenseRow(
                    name: "glaze (hoshidicts)",
                    license: "MIT",
                    url: "https://github.com/stephenberry/glaze",
                    text: mitLicense(copyright: "Copyright (c) 2019 - present, Stephen Berry")
                )
                LicenseRow(
                    name: "xxHash (hoshidicts)",
                    license: "BSD-2.0",
                    url: "https://github.com/Cyan4973/xxHash",
                    text: bsdLicensexxHash
                )
                LicenseRow(
                    name: "unordered_dense (hoshidicts)",
                    license: "MIT",
                    url: "https://github.com/martinus/unordered_dense",
                    text: mitLicense(copyright: "Copyright (c) 2022 Martin Leitner-Ankerl")
                )
                LicenseRow(
                    name: "zstd",
                    license: "BSD-3",
                    url: "https://github.com/facebook/zstd",
                    text: bsdLicenseZstd
                )
                LicenseRow(
                    name: "SwiftUI Introspect",
                    license: "MIT",
                    url: "https://github.com/siteline/swiftui-introspect",
                    text: mitLicense(copyright: "Copyright 2019 Timber Software")
                )
                LicenseRow(
                    name: "Textual",
                    license: "MIT",
                    url: "https://github.com/gonzalezreal/textual",
                    text: mitLicense(copyright: "Copyright (c) 2024 Guille Gonzalez")
                )
                LicenseRow(
                    name: "swiftui-math (Textual)",
                    license: "MIT",
                    url: "https://github.com/gonzalezreal/swiftui-math",
                    text: mitLicense(copyright: "Copyright (c) 2026 Guille Gonzalez\nCopyright (c) 2023 Computer Inspirations (SwiftMath)\nCopyright (c) 2013 MathChat (iosMath)")
                )
                LicenseRow(
                    name: "swift-concurrency-extras (Textual)",
                    license: "MIT",
                    url: "https://github.com/pointfreeco/swift-concurrency-extras",
                    text: mitLicense(copyright: "Copyright (c) 2023 Point-Free")
                )
                LicenseRow(
                    name: "EPUBKit",
                    license: "MIT",
                    url: "https://github.com/witekbobrowski/EPUBKit",
                    text: mitLicense(copyright: "Copyright (c) 2022 Witek Bobrowski")
                )
                LicenseRow(
                    name: "hoshidicts",
                    license: "GPLv3",
                    text: "Dictionary import and lookup by Manhhao."
                )
                LicenseRow(
                    name: "VLCKit 4.0.0-a22",
                    license: "LGPLv2.1",
                    url: "https://github.com/videolan/vlckit/tree/5d3535a664e7815765a5cee40d9b22527d7299cc",
                    text: """
                    Seiun includes VLCKit unchanged as a separate framework.
                    Copyright (C) 2007-2010 Pierre d'Herbemont
                    Copyright (C) 2007, 2013-2025 VLC authors and VideoLAN
                    LibVLC copyright © 1996-2026 the VideoLAN team

                    See GNU Lesser General Public License v2.1 in the License section above.
                    """
                )
                LicenseRow(
                    name: "Seiun Core",
                    license: "GPLv3",
                    url: "https://github.com/MKLOL/Seiun-Core",
                    text: "Seiun's own library with the rules for reading statistics, sync and dictionary lookup."
                )
                LicenseRow(
                    name: "Rust libraries (Seiun Core)",
                    license: "MIT",
                    url: "https://github.com/MKLOL/Seiun-Core/blob/164e90014a030820c52521bb288360d1ab05865c/Cargo.lock",
                    text: mitLicense(copyright: """
                    chrono: Copyright (c) 2014, Kang Seonghoon and contributors
                    chrono-tz: Copyright (c) 2016-2024 Benjamin Sago & the chronotope maintainers
                    memchr: Copyright (c) 2015 Andrew Gallant
                    num-traits: Copyright (c) 2014 The Rust Project Developers
                    phf: Copyright (c) 2014-2022 Steven Fackler, Yuki Okushi
                    siphasher: Copyright 2012-2016 The Rust Project Developers, Copyright 2016-2026 Frank Denis
                    serde, serde_json, itoa, zmij: by David Tolnay and Erick Tryzelaar
                    Rust standard library: Copyright (c) The Rust Project Contributors
                    """)
                )
            }
            
            Section("Attribution") {
                LicenseRow(
                    name: "Reader contributions",
                    license: "GPLv3",
                    text: "Hoshi Reader by HuangAntimony."
                )
                LicenseRow(
                    name: "AnkiConnect",
                    license: "GPLv3",
                    text: "AnkiConnect integration by KamWithK."
                )
                LicenseRow(
                    name: "Yomitan",
                    license: "GPLv3",
                    url: "https://github.com/yomidevs/yomitan",
                    text: nil
                )
                LicenseRow(
                    name: "ッツ Reader",
                    license: "BSD-3",
                    url: "https://github.com/ttu-ttu/ebook-reader",
                    text: bsdLicenseTtu
                )
                LicenseRow(
                    name: "JMdict",
                    license: "CC BY-SA 4.0",
                    url: "https://www.edrdg.org/wiki/index.php/JMdict-EDICT_Dictionary_Project",
                    text: "JMdict dictionary data © Electronic Dictionary Research and Development Group. The downloadable English edition is converted to Yomitan format by Yomidevs.",
                    licenseURL: "https://www.edrdg.org/edrdg/licence.html"
                )
                LicenseRow(
                    name: "Jiten frequency dictionary",
                    license: "CC BY-SA 4.0",
                    url: "https://jiten.moe/frequency-dictionaries",
                    text: "Frequency rankings by Jiten.",
                    licenseURL: "https://creativecommons.org/licenses/by-sa/4.0/"
                )
                LicenseRow(
                    name: "Kanji alive",
                    license: "CC-BY-4.0",
                    url: "https://github.com/kanjialive/kanji-data-media",
                    text: nil
                )
                LicenseRow(
                    name: "Tofugu/WaniKani Audio",
                    license: "CC-BY-SA-4.0",
                    url: "https://github.com/tofugu/japanese-vocabulary-pronunciation-audio",
                    text: nil
                )
            }
        }
        .seiunSettingsScreen()
        .navigationDestination(isPresented: $showPrivateAccess) {
            List {
                Section {
                    NavigationLink {
                        HttpSyncSettingsView()
                    } label: {
                        SettingsLabel("Private library", systemImage: "arrow.triangle.2.circlepath")
                    }
                } footer: {
                    Text("Enter a library token to sync books and reading progress. Some libraries also include podcasts.")
                }
                Section {
                    NavigationLink {
                        AiSettingsView()
                    } label: {
                        SettingsLabel("Translation provider", systemImage: "character.bubble")
                    }
                } footer: {
                    Text("Add your own provider key to ask about selected manga text or images.")
                }
            }
            .seiunSettingsScreen()
            .navigationTitle("Private settings")
        }
        .navigationTitle("About")
        .navigationBarTitleDisplayMode(.inline)
    }
    
    private var bsdLicenseZstd: String {
        """
        BSD License
        
        For Zstandard software
        
        Copyright (c) Meta Platforms, Inc. and affiliates. All rights reserved.
        
        Redistribution and use in source and binary forms, with or without modification,
        are permitted provided that the following conditions are met:
        
         * Redistributions of source code must retain the above copyright notice, this
           list of conditions and the following disclaimer.
        
         * Redistributions in binary form must reproduce the above copyright notice,
           this list of conditions and the following disclaimer in the documentation
           and/or other materials provided with the distribution.
        
         * Neither the name Facebook, nor Meta, nor the names of its contributors may
           be used to endorse or promote products derived from this software without
           specific prior written permission.
        
        THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
        ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
        WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
        DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
        ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
        (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
        LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
        ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
        (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
        SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
        """
    }
    
    private var bsdLicenseTtu: String {
        """
        BSD 3-Clause License
        
        Copyright (c) 2024, ッツ Reader Authors
        All rights reserved.
        
        Redistribution and use in source and binary forms, with or without
        modification, are permitted provided that the following conditions are met:
        
        1. Redistributions of source code must retain the above copyright notice, this
           list of conditions and the following disclaimer.
        
        2. Redistributions in binary form must reproduce the above copyright notice,
           this list of conditions and the following disclaimer in the documentation
           and/or other materials provided with the distribution.
        
        3. Neither the name of the copyright holder nor the names of its
           contributors may be used to endorse or promote products derived from
           this software without specific prior written permission.
        
        THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS"
        AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
        IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
        DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE
        FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL
        DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR
        SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER
        CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY,
        OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
        OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
        """
    }
    
    private var boostLicense: String {
        """
        Boost Software License - Version 1.0 - August 17th, 2003

        Permission is hereby granted, free of charge, to any person or organization
        obtaining a copy of the software and accompanying documentation covered by
        this license (the "Software") to use, reproduce, display, distribute,
        execute, and transmit the Software, and to prepare derivative works of the
        Software, and to permit third-parties to whom the Software is furnished to
        do so, all subject to the following:

        The copyright notices in the Software and this entire statement, including
        the above license grant, this restriction and the following disclaimer,
        must be included in all copies of the Software, in whole or in part, and
        all derivative works of the Software, unless such copies or derivative
        works are solely in the form of machine-executable object code generated by
        a source language processor.

        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
        FITNESS FOR A PARTICULAR PURPOSE, TITLE AND NON-INFRINGEMENT. IN NO EVENT
        SHALL THE COPYRIGHT HOLDERS OR ANYONE DISTRIBUTING THE SOFTWARE BE LIABLE
        FOR ANY DAMAGES OR OTHER LIABILITY, WHETHER IN CONTRACT, TORT OR OTHERWISE,
        ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER
        DEALINGS IN THE SOFTWARE.
        """
    }

    private var bsdLicensexxHash: String {
        """
        xxHash Library
        Copyright (c) 2012-2021 Yann Collet
        All rights reserved.
        
        BSD 2-Clause License (https://www.opensource.org/licenses/bsd-license.php)
        
        Redistribution and use in source and binary forms, with or without modification,
        are permitted provided that the following conditions are met:
        
        * Redistributions of source code must retain the above copyright notice, this
          list of conditions and the following disclaimer.
        
        * Redistributions in binary form must reproduce the above copyright notice, this
          list of conditions and the following disclaimer in the documentation and/or
          other materials provided with the distribution.
        
        THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS "AS IS" AND
        ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE IMPLIED
        WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR PURPOSE ARE
        DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT HOLDER OR CONTRIBUTORS BE LIABLE FOR
        ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES
        (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES;
        LOSS OF USE, DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON
        ANY THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
        (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE OF THIS
        SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
        """
    }
    
    private func mitLicense(copyright: String) -> String {
        """
        MIT License
        
        \(copyright)
        
        Permission is hereby granted, free of charge, to any person obtaining a copy
        of this software and associated documentation files (the "Software"), to deal
        in the Software without restriction, including without limitation the rights
        to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
        copies of the Software, and to permit persons to whom the Software is
        furnished to do so, subject to the following conditions:
        
        The above copyright notice and this permission notice shall be included in all
        copies or substantial portions of the Software.
        
        THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
        IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
        FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
        AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
        LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
        OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
        SOFTWARE.
        """
    }
}

private struct LicenseTextView: View {
    let file: String

    var body: some View {
        ScrollView {
            // Long texts scroll smoothly only when their paragraphs are separate views.
            LazyVStack(alignment: .leading, spacing: 8) {
                ForEach(Array(paragraphs.enumerated()), id: \.offset) { Text(verbatim: $0.element) }
            }
            .font(.caption)
            .padding()
        }
        .seiunScreen()
        .navigationTitle(file)
        .navigationBarTitleDisplayMode(.inline)
    }

    private var paragraphs: [String] {
        let text = Bundle.main.url(forResource: file, withExtension: "txt").flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return (text ?? "https://www.gnu.org/licenses/").components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }
}

private struct LicenseRow: View {
    let name: String
    let license: String
    var url: String? = nil
    let text: String?
    var licenseURL: String? = nil

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 8) {
                if let url, let source = URL(string: url) {
                    Link("Source", destination: source)
                }
                if let licenseURL, let licenseLink = URL(string: licenseURL) {
                    Link("License terms", destination: licenseLink)
                }
                if let text { Text(verbatim: text) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .textSelection(.enabled)
        } label: {
            label
        }
        .environment(\.openURL, OpenURLAction { url in
            url.scheme == "https" ? .systemAction : .discarded
        })
    }
    
    private var label: some View {
        HStack {
            Text(name)
            Spacer()
            Text(license)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}
