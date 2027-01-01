//
//  ShelfManagementView.swift
//  Hoshi Reader
//
//  Copyright © 2026 Manhhao.
//  SPDX-License-Identifier: GPL-3.0-or-later
//

import SwiftUI

struct ShelfManagementView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(UserConfig.self) private var userConfig
    var viewModel: BookshelfViewModel
    @State private var newShelfName = ""
    @State private var editMode: EditMode = .inactive

    private var proposedName: String? {
        let name = newShelfName.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty || viewModel.shelves.contains(where: { $0.name == name }) ? nil : name
    }
    
    var body: some View {
        @Bindable var userConfig = userConfig
        NavigationStack {
            List {
                Section {
                    Toggle("Reading Shelf", isOn: $userConfig.bookshelfShowReading)
                } footer: {
                    Text("Shows books you've started but not finished.")
                }
                
                Section("Shelves") {
                    ForEach(viewModel.shelves, id: \.name) { shelf in
                        Text(shelf.name)
                    }
                    .onDelete { indexSet in
                        let names = indexSet.compactMap { viewModel.shelves.indices.contains($0) ? viewModel.shelves[$0].name : nil }
                        for name in names {
                            viewModel.deleteShelf(name: name)
                        }
                    }
                    .onMove { source, destination in
                        viewModel.moveShelves(from: source, to: destination)
                    }
                }
                
                Section("Add Shelf") {
                    HStack {
                        TextField("Shelf name", text: $newShelfName)
                        Button {
                            if let name = proposedName {
                                viewModel.createShelf(name: name)
                                newShelfName = ""
                            }
                        } label: {
                            Image(systemName: "plus")
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .accessibilityLabel("Add Shelf")
                        .disabled(proposedName == nil)
                        .buttonStyle(.borderless)
                    }
                }
            }
            .seiunSettingsScreen()
            .navigationTitle("Manage Shelves")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                if editMode != .active {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done") { dismiss() }
                    }
                }
            }
            .environment(\.editMode, $editMode)
        }
    }
}
