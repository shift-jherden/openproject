# frozen_string_literal: true

#-- copyright
# OpenProject is an open source project management software.
# Copyright (C) the OpenProject GmbH
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License version 3.
#
# OpenProject is a fork of ChiliProject, which is a fork of Redmine. The copyright follows:
# Copyright (C) 2006-2013 Jean-Philippe Lang
# Copyright (C) 2010-2013 the ChiliProject Team
#
# This program is free software; you can redistribute it and/or
# modify it under the terms of the GNU General Public License
# as published by the Free Software Foundation; either version 2
# of the License, or (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program. If not, see <https://www.gnu.org/licenses/>.
#
# See COPYRIGHT and LICENSE files for more details.
#++

require "spec_helper"
require_module_spec_helper

RSpec.describe SemanticIndex do
  include_context "with an embedding model offered"

  subject(:semantic_index) { build(:semantic_index) }

  it "starts out as not indexed" do
    expect(semantic_index.save).to be(true)
    expect(semantic_index.reload).to be_not_indexed
  end

  describe "#prefill_from_model" do
    subject(:semantic_index) { described_class.new(llm_model: first_model) }

    let(:first_model) do
      create(:llm_model, llm_connection: connection, admin_context_window: 8_192, embedding_vector_dimensions: 1024)
    end
    let(:second_model) do
      create(:llm_model, llm_connection: connection, admin_context_window: 32_768, embedding_vector_dimensions: 768)
    end

    it "fills blank values from the chosen model" do
      semantic_index.prefill_from_model(previous: nil)

      expect(semantic_index).to have_attributes(context_token_length: 8_192, embedding_vector_dimensions: 1024)
    end

    it "replaces what the previous model filled in" do
      semantic_index.prefill_from_model(previous: nil)
      semantic_index.llm_model = second_model

      semantic_index.prefill_from_model(previous: first_model)

      expect(semantic_index).to have_attributes(context_token_length: 32_768, embedding_vector_dimensions: 768)
    end

    it "keeps a value an administrator typed" do
      semantic_index.assign_attributes(llm_model: second_model, context_token_length: 4096,
                                       embedding_vector_dimensions: 512)

      semantic_index.prefill_from_model(previous: first_model)

      expect(semantic_index).to have_attributes(context_token_length: 4096, embedding_vector_dimensions: 512)
    end

    it "takes the model's own dimensions when it does not support custom dimensions" do
      create(:llm_capability_verdict, llm_connection: connection, model_id: second_model.external_id,
                                      capability: "custom_dimensions", state: "unsupported")
      semantic_index.assign_attributes(llm_model: second_model, embedding_vector_dimensions: 512)

      semantic_index.prefill_from_model(previous: first_model)

      expect(semantic_index).to have_attributes(embedding_vector_dimensions: 768, send_dimensions: false)
    end

    it "leaves a value empty when the chosen model does not know it" do
      semantic_index.prefill_from_model(previous: nil)
      semantic_index.llm_model = create(:llm_model, llm_connection: connection)

      semantic_index.prefill_from_model(previous: first_model)

      expect(semantic_index).to have_attributes(context_token_length: nil, embedding_vector_dimensions: nil)
    end
  end

  it "requires a title" do
    semantic_index.title = ""

    expect(semantic_index).not_to be_valid
    expect(semantic_index.errors.details[:title]).to include(error: :blank)
  end

  %i[embedding_vector_dimensions context_token_length].each do |attribute|
    it "requires a positive integer #{attribute}" do
      semantic_index.public_send(:"#{attribute}=", 0)

      expect(semantic_index).not_to be_valid
      expect(semantic_index.errors.details[attribute]).to include(a_hash_including(error: :greater_than))
    end
  end

  it "rejects embedding vector dimensions above the supported maximum" do
    semantic_index.embedding_vector_dimensions = WorkPackageEmbedding::DIMENSIONS + 1

    expect(semantic_index).not_to be_valid
    expect(semantic_index.errors.details[:embedding_vector_dimensions])
      .to include(a_hash_including(error: :less_than_or_equal_to, value: WorkPackageEmbedding::DIMENSIONS + 1))
  end

  describe "slots" do
    it "takes the lowest free slot" do
      first = create(:semantic_index)
      create(:semantic_index)
      first.destroy!

      expect(described_class.free_slot).to eq(1)
    end

    it "is limited to five" do
      create_list(:semantic_index, 5)

      expect(described_class).to be_limit_reached
      expect(semantic_index).not_to be_valid
      expect(semantic_index.errors.details[:base]).to include(error: :limit_reached, count: 5)
    end

    it "rejects a slot that is taken" do
      create(:semantic_index, slot: 2)
      semantic_index.slot = 2

      expect(semantic_index).not_to be_valid
      expect(semantic_index.errors.details[:slot]).to include(a_hash_including(error: :taken))
    end

    it "rejects a slot outside the range" do
      semantic_index.slot = 6

      expect(semantic_index).not_to be_valid
      expect(semantic_index.errors.details[:slot]).to include(a_hash_including(error: :inclusion))
    end
  end

  describe "#requested_dimensions" do
    it "is the index's dimensions while it sends them" do
      semantic_index = build(:semantic_index, embedding_vector_dimensions: 512, send_dimensions: true)

      expect(semantic_index.requested_dimensions).to eq(512)
    end

    it "is nil while it does not" do
      semantic_index = build(:semantic_index, embedding_vector_dimensions: 512, send_dimensions: false)

      expect(semantic_index.requested_dimensions).to be_nil
    end

    it "does not follow a later change of the model's support" do
      semantic_index = create(:semantic_index, model_identifier: "bge-m3", embedding_vector_dimensions: 512)
      connection.capability_verdicts.find_by!(model_id: "bge-m3", capability: "custom_dimensions")
                .update!(state: "unsupported")

      expect(semantic_index.reload.requested_dimensions).to eq(512)
    end
  end

  describe "#start_indexing!" do
    %w[not_indexed failed ready].each do |state|
      it "starts indexing from #{state} and clears the previous error" do
        semantic_index = create(:semantic_index, state:, error_message: "Some Error")

        semantic_index.start_indexing!

        expect(semantic_index.reload).to have_attributes(state: "indexing", error_message: nil)
      end
    end

    it "refuses to start while indexing" do
      semantic_index = create(:semantic_index, state: "indexing")

      expect { semantic_index.start_indexing! }.to raise_error(SemanticIndex::InvalidTransitionError)
      expect(semantic_index.reload).to be_indexing
    end
  end

  describe "finishing indexing" do
    let(:semantic_index) { create(:semantic_index, state: "indexing") }

    it "becomes ready" do
      semantic_index.finish_indexing!

      expect(semantic_index.reload).to be_ready
    end

    it "fails with an error message" do
      semantic_index.fail_indexing!("Some Error")

      expect(semantic_index.reload).to have_attributes(state: "failed", error_message: "Some Error")
    end

    it "refuses unless indexing" do
      semantic_index.update!(state: "not_indexed")

      expect { semantic_index.finish_indexing! }.to raise_error(SemanticIndex::InvalidTransitionError)
      expect { semantic_index.fail_indexing!("Some Error") }.to raise_error(SemanticIndex::InvalidTransitionError)
    end
  end

  describe "#stop_indexing!" do
    let(:semantic_index) { create(:semantic_index, state: "indexing", error_message: "Some Error") }

    it "returns to not indexed and clears the error" do
      semantic_index.stop_indexing!

      expect(semantic_index.reload).to have_attributes(state: "not_indexed", error_message: nil)
    end

    it "refuses unless indexing" do
      semantic_index.update!(state: "ready")

      expect { semantic_index.stop_indexing! }.to raise_error(SemanticIndex::InvalidTransitionError)
      expect(semantic_index.reload).to be_ready
    end
  end

  describe "#searchable?" do
    it "is true in every state except not_indexed" do
      %w[indexing ready failed].each do |state|
        expect(create(:semantic_index, state:)).to be_searchable, "expected #{state} to be searchable"
      end

      expect(create(:semantic_index, state: "not_indexed")).not_to be_searchable
    end
  end

  describe "#active?" do
    let(:semantic_index) { create(:semantic_index, state: "ready") }

    it "is active once the semantic search binding references it" do
      expect { connection.feature_bindings.create!(feature_key: "semantic_search", semantic_index:) }
        .to change(semantic_index, :active?).from(false).to(true)
    end

    it "cannot be destroyed while active" do
      connection.feature_bindings.create!(feature_key: "semantic_search", semantic_index:)

      expect(semantic_index.destroy).to be(false)
      expect(described_class.exists?(semantic_index.id)).to be(true)
    end
  end
end
