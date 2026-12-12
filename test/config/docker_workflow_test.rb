# frozen_string_literal: true

require "test_helper"
require "json"
require "yaml"

class DockerWorkflowTest < ActiveSupport::TestCase
  setup do
    @workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/docker.yml"), aliases: true)
    @triggers = @workflow["on"] || @workflow.fetch(true)
    @jobs = @workflow.fetch("jobs")
  end

  test "fork images publish from main, version tags, or a manual run" do
    assert_equal [ "main" ], @triggers.dig("push", "branches")
    assert_equal [ "v*" ], @triggers.dig("push", "tags")
    assert @triggers.key?("workflow_dispatch")
    refute @triggers.key?("schedule")
    refute @triggers.key?("pull_request")
    assert_equal "read", @workflow.dig("permissions", "contents")
    assert_equal "write", @workflow.dig("permissions", "packages")
    assert_equal false, @workflow.dig("concurrency", "cancel-in-progress")
  end

  test "Kindle and library tests gate image publication" do
    test_steps = @jobs.fetch("test").fetch("steps")
    commands = test_steps.filter_map { |step| step["run"] }

    assert commands.any? { |command| command.include?("calibre") && command.include?("libvips") }
    assert commands.any? { |command| command.include?("db:test:prepare") }
    assert commands.any? do |command|
      command.include?("test/controllers/kindle_controller_test.rb") &&
        command.include?("test/controllers/library_controller_test.rb")
    end
    assert_equal "test", @jobs.dig("publish", "needs")
  end

  test "publishes paired multi-architecture images to this fork's GHCR namespace" do
    steps = @jobs.fetch("publish").fetch("steps")
    login = steps.find { |step| step["name"] == "Log in to GHCR" }
    assert_equal "ghcr.io", login.dig("with", "registry")
    assert_equal "${{ secrets.GITHUB_TOKEN }}", login.dig("with", "password")

    shelfarr = steps.find { |step| step["name"] == "Shelfarr image tags" }
    companion = steps.find { |step| step["name"] == "Companion image tags" }
    assert_equal "ghcr.io/${{ github.repository }}", shelfarr.dig("with", "images")
    assert_equal "ghcr.io/${{ github.repository }}-libation", companion.dig("with", "images")
    [ shelfarr, companion ].each do |step|
      tags = step.dig("with", "tags")
      assert_includes tags, "type=raw,value=latest"
      assert_includes tags, "type=sha,prefix=sha-"
      assert_includes tags, "type=ref,event=tag"
    end

    builds = steps.select { |step| step["name"]&.start_with?("Build and push ") }
    assert_equal 2, builds.length
    assert_equal [ ".", "./services/libation_companion" ],
      builds.map { |step| step.dig("with", "context") }
    builds.each do |step|
      assert_equal true, step.dig("with", "push")
      assert_equal "linux/amd64,linux/arm64", step.dig("with", "platforms")
    end
  end

  test "workflow actions use immutable commit references" do
    %w[ci.yml docker.yml].each do |filename|
      workflow = YAML.safe_load_file(Rails.root.join(".github/workflows", filename), aliases: true)
      workflow.fetch("jobs").each_value do |job|
        job.fetch("steps", []).each do |step|
          reference = step["uses"]
          next if reference.blank? || reference.start_with?("./")

          assert_match %r{\A[^@]+@[0-9a-f]{40}\z}, reference,
            "#{filename} must pin #{reference.inspect} to a full commit SHA"
        end
      end
    end
  end

  test "pull request CI validates the companion without publishing" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    companion_commands = jobs.fetch("companion").fetch("steps").filter_map { |step| step["run"] }
    container_build = jobs.fetch("container").fetch("steps").find do |step|
      step["name"] == "Build Shelfarr image"
    end

    assert companion_commands.any? { |command| command.include?("dotnet restore") && command.include?("--locked-mode") }
    assert companion_commands.any? { |command| command.include?("dotnet format") && command.include?("--verify-no-changes") }
    assert companion_commands.any? { |command| command.include?("dotnet test") && command.include?("--no-restore") }
    assert companion_commands.any? { |command| command.include?("container-smoke.sh") }
    assert_equal false, container_build.dig("with", "push")
  end

  test "companion build inputs and upstream source are immutable" do
    dockerfile = Rails.root.join("services/libation_companion/Dockerfile").read
    notice = Rails.root.join("services/libation_companion/THIRD_PARTY_NOTICES.md").read
    sdk = JSON.parse(Rails.root.join("services/libation_companion/global.json").read)
    packaged_license = Rails.root.join("services/libation_companion/LICENSES/Libation-GPL-3.0.txt").binread

    assert dockerfile.start_with?(
      "# syntax=docker/dockerfile:1.7@sha256:a57df69d0ea827fb7266491f2813635de6f17269be881f696fbfdf2d83dda33e"
    )
    assert_includes dockerfile,
      "mcr.microsoft.com/dotnet/sdk:10.0.404-noble@sha256:fe0fd4e93bd2fbb47c883b7a6369e5c8d3db8bf01cdc5981f6ee35fbdf3ff4fb"
    assert_includes dockerfile,
      "rmcrackan/libation:14.2.5@sha256:7bb47a417311d154c6691747320d0b62ce15527280ad99f0e2a85ac9a6b07e40"
    assert_includes dockerfile, "8003ae6f29ef28f057e1df994da13817dbdda670"
    assert_includes dockerfile, "Libation-14.2.5-source.tar.gz"
    assert_includes dockerfile, "c7f637fe147bb319aab5dfa337e060ed2cfea17e7ac3929297378e72a8a38fc4"
    assert_equal "10.0.404", sdk.dig("sdk", "version")
    assert_equal "disable", sdk.dig("sdk", "rollForward")
    assert_equal Rails.root.join("LICENSE").binread, packaged_license
    assert_includes notice, "Version: `14.2.5`"
    assert_includes notice,
      "Manifest digest: `sha256:7bb47a417311d154c6691747320d0b62ce15527280ad99f0e2a85ac9a6b07e40`"
    assert_includes notice, "Source commit: `8003ae6f29ef28f057e1df994da13817dbdda670`"
    assert_includes notice,
      "Source snapshot SHA-256: `c7f637fe147bb319aab5dfa337e060ed2cfea17e7ac3929297378e72a8a38fc4`"
  end
end
