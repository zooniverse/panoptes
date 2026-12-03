require 'spec_helper'

RSpec.describe Subjects::Remover do
  let(:workflow) { create(:workflow_with_subjects) }
  let(:subject_set) do
    create(:subject_set_with_subjects, workflows: [workflow])
  end
  let(:subjects) { subject_set.subjects }
  let(:subject_record) { subjects.sample }
  let!(:linked_sws) do
    create(
      :subject_workflow_status,
      workflow: workflow,
      subject: subject_record,
      classifications_count: 0
    )
  end
  let(:panoptes_client) { instance_double(Panoptes::Client) }
  let(:remover) { described_class.new(subject_record.id, panoptes_client) }

  describe 'explicit hard deletion' do
    context 'when removing a used subject' do
      let(:classification) { create(:classification, subjects: [subject_record]) }
      let!(:collection) { create(:collection, subjects: [subject_record], default_subject: subject_record) }
      let!(:recent) { create(:recent, subject: subject_record, classification: classification) }

      before do
        linked_sws.update!(classifications_count: 5, retired_at: Time.current)
        remover.cleanup(hard_delete: true)
      end

      it 'removes the subject' do
        expect(Subject.where(id: subject_record.id)).not_to exist
      end

      it 'removes subject memberships, workflow counts and recent activity' do
        expect(SetMemberSubject.where(subject_id: subject_record.id)).not_to exist
        expect(SubjectWorkflowStatus.where(id: linked_sws.id)).not_to exist
        expect(Recent.where(id: recent.id)).not_to exist
      end

      it 'preserves classifications without the deleted subject link' do
        expect(classification.reload.subjects).to be_empty
      end

      it 'preserves the collection with its membership, counter and cover updated' do
        expect(collection.reload).to have_attributes(subject_ids: [], subjects_count: 0, default_subject_id: nil)
      end
    end

    it 'uses the existing media removal callback for locations and attached images' do
      location = create(:medium, linked: subject_record)
      image = create(:medium, linked: subject_record, type: 'subject_attached_image')
      external = create(:medium, linked: subject_record, external_link: true)
      Sidekiq::Worker.clear_all

      remover.cleanup(hard_delete: true)

      expect(Medium.where(id: [location.id, image.id, external.id])).not_to exist
      expect(MediumRemovalWorker.jobs.map { |job| job['args'].first }).to match_array([location.src, image.src])
    end

    it 'does not enqueue storage removal when subject deletion rolls back' do
      location = create(:medium, linked: subject_record)
      collection = create(:collection, subjects: [subject_record])
      tutorial_workflow = create(:workflow, tutorial_subject: subject_record)
      allow(Subject).to receive(:find_by).with(id: subject_record.id).and_return(subject_record)
      allow(subject_record).to receive(:delete).and_wrap_original do |original|
        original.call
        raise ActiveRecord::StatementInvalid
      end

      expect { remover.cleanup(hard_delete: true) }.to raise_error(ActiveRecord::StatementInvalid)

      expect([Subject.find(subject_record.id), location.reload]).to all(be_persisted)
      expect(collection.reload.subjects).to include(subject_record)
      expect(tutorial_workflow.reload.tutorial_subject_id).to eq(subject_record.id)
      expect(MediumRemovalWorker.jobs).to be_empty
    end

    it 'retries media enqueueing even after the subject has been deleted' do
      location = create(:medium, linked: subject_record)
      allow(MediumRemovalWorker).to receive(:perform_async).and_raise(Timeout::Error)

      expect { remover.cleanup(hard_delete: true) }.to raise_error(Timeout::Error)
      expect(Subject.where(id: subject_record.id)).not_to exist
      expect(location.reload).to be_persisted

      allow(MediumRemovalWorker).to receive(:perform_async).and_call_original
      remover.cleanup(hard_delete: true)

      expect(Medium.where(id: location.id)).not_to exist
      expect(MediumRemovalWorker.jobs.last['args'].first).to eq(location.src)
    end

    it 'retries remaining media without repeating a successful enqueue' do
      first = create(:medium, linked: subject_record)
      second = create(:medium, linked: subject_record, type: 'subject_attached_image')
      allow(MediumRemovalWorker).to receive(:perform_async).and_call_original
      allow(MediumRemovalWorker).to receive(:perform_async).with(second.src, anything).and_raise(Timeout::Error)

      expect { remover.cleanup(hard_delete: true) }.to raise_error(Timeout::Error)
      expect(Subject.where(id: subject_record.id)).not_to exist
      expect(Medium.where(id: first.id)).not_to exist

      allow(MediumRemovalWorker).to receive(:perform_async).with(second.src, anything).and_call_original
      remover.cleanup(hard_delete: true)

      expect(Medium.where(id: second.id)).not_to exist
      expect(MediumRemovalWorker.jobs.map { |job| job['args'].first }).to match_array([first.src, second.src])
    end

    it 'clears tutorial references while preserving the workflow' do
      tutorial_workflow = create(:workflow, tutorial_subject: subject_record)

      remover.cleanup(hard_delete: true)

      expect(tutorial_workflow.reload.tutorial_subject_id).to be_nil
      expect(Subject.where(id: subject_record.id)).not_to exist
    end

    context 'with historical gold-standard annotations' do
      let!(:annotation) { create(:gold_standard_annotation, subject: subject_record) }
      let!(:location) { create(:medium, linked: subject_record) }

      it 'does not rewrite historical annotations to force deletion' do
        original_attributes = annotation.reload.attributes

        expect { remover.cleanup(hard_delete: true) }.to raise_error(ActiveRecord::InvalidForeignKey)

        expect(annotation.reload.attributes).to eq(original_attributes)
      end

      it 'rolls back subject deletion without enqueueing media removal' do
        expect { remover.cleanup(hard_delete: true) }.to raise_error(ActiveRecord::InvalidForeignKey)

        expect(subject_record.reload).to be_persisted
        expect(location.reload).to be_persisted
        expect(MediumRemovalWorker.jobs).to be_empty
      end

      it 'restores classification links when deletion is blocked' do
        expect { remover.cleanup(hard_delete: true) }.to raise_error(ActiveRecord::InvalidForeignKey)

        expect(annotation.classification.reload.subjects).to include(subject_record)
      end
    end

    it 'removes current recents without changing another subjects activity' do
      other_subject = create(:subject)
      classification = create(:classification, subjects: [subject_record, other_subject])
      recent = create(:recent, subject: subject_record, classification: classification)
      other_recent = create(:recent, subject: other_subject, classification: classification)

      remover.cleanup(hard_delete: true)

      expect(Recent.where(id: recent.id)).not_to exist
      expect(other_recent.reload).to be_persisted
    end

    it 'preserves other subjects and their classification, collection, and media links' do
      other_subject = create(:subject)
      classification = create(:classification, subjects: [subject_record, other_subject])
      collection = create(:collection, subjects: [subject_record, other_subject], default_subject: other_subject)
      other_media = create(:medium, linked: other_subject)

      remover.cleanup(hard_delete: true)

      expect(classification.reload.subject_ids).to eq([other_subject.id])
      expect(collection.reload).to have_attributes(subject_ids: [other_subject.id], subjects_count: 1, default_subject_id: other_subject.id)
      expect(other_media.reload).to be_persisted
    end

    it 'clears cover references even when the subject is not a collection member' do
      collection = create(:collection, default_subject: subject_record)

      remover.cleanup(hard_delete: true)

      expect(collection.reload.default_subject_id).to be_nil
      expect(Subject.where(id: subject_record.id)).not_to exist
    end

    it 'cleans remaining attached images when a retry starts after subject deletion' do
      image = create(:medium, linked: subject_record, type: 'subject_attached_image')
      linked_sws.delete
      subject_record.delete

      remover.cleanup(hard_delete: true)

      expect(Medium.where(id: image.id)).not_to exist
      expect(MediumRemovalWorker.jobs.last['args'].first).to eq(image.src)
    end

    it 'bypasses Talk and other-set checks only for explicit hard deletion' do
      create(:set_member_subject, subject: subject_record)
      allow(panoptes_client).to receive(:discussions)

      expect(remover.cleanup(hard_delete: true)).to be(true)
      expect(panoptes_client).not_to have_received(:discussions)
    end

    it 'notifies existing selector and counter workers' do
      allow(NotifySubjectSelectorOfRetirementWorker).to receive(:perform_async)
      allow(SubjectSetSubjectCounterWorker).to receive(:perform_async)
      allow(WorkflowRetiredCountWorker).to receive(:perform_async)

      remover.cleanup(hard_delete: true)

      expect(NotifySubjectSelectorOfRetirementWorker).to have_received(:perform_async).with(subject_record.id, workflow.id)
      expect(SubjectSetSubjectCounterWorker).to have_received(:perform_async).with(subject_set.id)
      expect(WorkflowRetiredCountWorker).to have_received(:perform_async).with(workflow.id)
    end

    it 'is safe to repeat once the subject and media are gone' do
      remover.cleanup(hard_delete: true)

      expect { remover.cleanup(hard_delete: true) }.not_to raise_error
    end
  end

  describe "#cleanup" do
    describe "testing the client configuration" do
      it "should setup the panoptes client with the correct env" do
        expect(Panoptes::Client)
          .to receive(:new)
          .with(env: Rails.env)
        described_class.new(subject_record.id)
      end
    end

    context "with a client test double testing the client configuration" do
      let(:discussions) { [] }

      before do
        allow(panoptes_client)
          .to receive(:discussions)
          .with({ focus_id: subject_record.id, focus_type: 'Subject' })
          .and_return(discussions)
      end

      context "without a real subject" do
        let(:linked_sws) { nil }
        let(:subject_record) { instance_double(Subject, id: 100) }

        it "should ignore non existant subject ids" do
          expect(remover.cleanup).to be_falsey
        end
      end

      it "should not remove a subject that has been classified" do
        create(:classification, subjects: [subject_record])
        expect(remover.cleanup).to be_falsey
      end

      it "should not remove a subject that has been collected" do
        create(:collection, subjects: [subject_record])
        expect(remover.cleanup).to be_falsey
      end

      context "with a talk discussions" do
        let(:discussions) { [{"dummy" => "discussion"}] }

        it "should not remove a subject that has been in a talk discussion" do
          expect(remover.cleanup).to be_falsey
        end
      end

      it "should remove a subject that has not been used" do
        remover.cleanup
        expect { Subject.find(subject_record.id) }.to raise_error(ActiveRecord::RecordNotFound)
      end

      context "with a non-zero count sws record" do
        let(:linked_sws) do
          create(
            :subject_workflow_status,
            workflow: workflow,
            subject: subject_record,
            classifications_count: 10
          )
        end
        it "should not remove a subject that has a non-zero count a sws record" do
          expect(remover.cleanup).to be_falsey
        end
      end

      context "with a retired count sws record" do
        let(:linked_sws) do
          create(
            :subject_workflow_status,
            workflow: workflow,
            subject: subject_record,
            retired_at: Time.now,
            retirement_reason: :flagged
          )
        end
        it "should not remove a subject that has a retired sws record" do
          expect(remover.cleanup).to be_falsey
        end
      end

      it "should remove the associated set_member_subjects" do
        sms_ids = subject_record.set_member_subjects.map(&:id)
        remover.cleanup
        expect { SetMemberSubject.find(sms_ids) }.to raise_error(ActiveRecord::RecordNotFound)
      end

      context 'when subject_set_id is param in init' do
        let(:remover_with_subject_set) {
          described_class.new(subject_record.id, panoptes_client, subject_set.id)
        }

        it 'removes a subject that has not been used' do
          remover_with_subject_set.cleanup
          expect { Subject.find(subject_record.id) }.to raise_error(ActiveRecord::RecordNotFound)
        end

        it 'does not remove a subject that has been classified' do
          create(:classification, subjects: [subject_record])
          expect(remover_with_subject_set.cleanup).to be_falsey
        end

        context 'with multiple subject sets' do
          let(:alternate_subject_set) { create(:subject_set) }
          let(:remover) { described_class.new(subject_record.id, panoptes_client, alternate_subject_set.id) }
          let(:new_sms) { create(:set_member_subject, subject: subject_record, subject_set: alternate_subject_set) }

          it 'does not remove subjects associated with multiple set_member_subjects' do
            remover.cleanup
            expect(Subject.where(id: subject_record.id)).to exist
          end
        end
      end

      it "should remove the associated media resources" do
        locations = subjects.map { |s| create(:medium, linked: s) }
        media_ids = subject_record.reload.locations.map(&:id)
        remover.cleanup
        expect { Medium.find(media_ids) }.to raise_error(ActiveRecord::RecordNotFound)
      end

      it "notify selector service about the subject removal" do
        expect(NotifySubjectSelectorOfRetirementWorker)
          .to receive(:perform_async)
          .with(subject_record.id, workflow.id)
        remover.cleanup
      end
    end
  end
end
