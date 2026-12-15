//
//  LocalModelList.swift
//  Hex
//
//  The Local option of AI Transforms: the catalog models, in the style of the Transcription Model list.
//

import ComposableArchitecture
import HexCore
import Inject
import SwiftUI

struct LocalModelList: View {
	@ObserveInjection var inject
	@Bindable var store: StoreOf<LocalModelsFeature>

	var body: some View {
		VStack(alignment: .leading, spacing: 10) {
			VStack(alignment: .leading, spacing: 10) {
				ForEach(LocalModelCatalog.models) { model in
					LocalModelRow(store: store, model: model)
				}
			}
			.overlay(
				RoundedRectangle(cornerRadius: 8)
					.stroke(Color.accentColor, lineWidth: store.shouldFlashLocalModels ? 3 : 0)
					.animation(.easeInOut(duration: 0.5).repeatCount(3, autoreverses: true), value: store.shouldFlashLocalModels)
			)

			if let error = store.list.error {
				Text(error)
					.foregroundColor(.red)
					.font(.caption)
			}
		}
		.task {
			await store.send(.refresh).finish()
		}
		.enableInjection()
	}
}

private struct LocalModelRow: View {
	@ObserveInjection var inject
	@Bindable var store: StoreOf<LocalModelsFeature>
	let model: LocalModel

	private var isSelected: Bool { store.selectedModelID == model.id }
	private var isDownloaded: Bool { store.list.isDownloaded(model.id) }
	private var progress: Double? {
		guard let active = store.list.activeDownload, active.modelID == model.id else { return nil }
		return active.progress
	}

	private var sizeText: String {
		String(format: "%.1fGB", Double(model.totalBytes) / 1_000_000_000)
	}

	var body: some View {
		Button(action: { store.send(.selectModel(model.id)) }) {
			HStack(alignment: .center, spacing: 12) {
				Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
					.foregroundStyle(isSelected ? .blue : .secondary)

				VStack(alignment: .leading, spacing: 6) {
					Text(model.displayName)
						.font(.headline)
					HStack(spacing: 16) {
						HStack(spacing: 6) {
							StarRatingView(model.accuracyStars)
							Text("Accuracy").font(.caption2).foregroundStyle(.secondary)
						}
						HStack(spacing: 6) {
							StarRatingView(model.speedStars)
							Text("Speed").font(.caption2).foregroundStyle(.secondary)
						}
					}
				}

				Spacer(minLength: 12)

				HStack(spacing: 12) {
					Text(sizeText)
						.foregroundStyle(.secondary)
						.font(.subheadline)
						.frame(width: 72, alignment: .trailing)

					ZStack {
						if let progress {
							ProgressView(value: progress)
								.progressViewStyle(.circular)
								.controlSize(.small)
								.tint(.blue)
								.frame(width: 24, height: 24)
								.help("Downloading… \(Int(progress * 100))%")
						} else if isDownloaded {
							Image(systemName: "checkmark.circle.fill")
								.foregroundStyle(.green)
								.frame(width: 24, height: 24)
								.help("Downloaded")
						} else {
							Button {
								store.send(.selectModel(model.id))
								store.send(.downloadModel(model.id))
							} label: {
								Image(systemName: "arrow.down.circle")
							}
							.buttonStyle(.borderless)
							.help("Download")
							.frame(width: 24, height: 24)
						}
					}
				}
			}
			.padding(10)
			.background(
				RoundedRectangle(cornerRadius: 10)
					.fill(isSelected ? Color.blue.opacity(0.08) : Color(NSColor.controlBackgroundColor))
			)
			.overlay(
				RoundedRectangle(cornerRadius: 10)
					.stroke(isSelected ? Color.blue.opacity(0.35) : Color.gray.opacity(0.18))
			)
			.contentShape(.rect)
		}
		.buttonStyle(.plain)
		.contextMenu {
			if progress != nil {
				Button("Cancel Download", role: .destructive) { store.send(.cancelDownload) }
			}
			if isDownloaded {
				Button("Show in Finder") { store.send(.showInFinder(model.id)) }
				Button("Delete", role: .destructive) { store.send(.deleteModel(model.id)) }
			}
		}
		.enableInjection()
	}
}
