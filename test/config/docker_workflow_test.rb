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

  test "fork images publish on main, version tags, or manual dispatch" do
    assert_equal [ "main" ], @triggers.dig("push", "branches")
    assert_equal [ "v*" ], @triggers.dig("push", "tags")
    assert @triggers.key?("workflow_dispatch")
    refute @triggers.key?("schedule")
    assert_equal "write", @workflow.dig("permissions", "packages")
    assert_equal "read", @workflow.dig("permissions", "contents")
    assert_equal false, @workflow.dig("concurrency", "cancel-in-progress")
  end

  test "publishing waits for a Kindle and library test run" do
    test_steps = @jobs.fetch("test").fetch("steps")
    commands = test_steps.filter_map { |step| step["run"] }

    assert_equal "test", @jobs.fetch("publish").fetch("needs")
    assert commands.any? { |command| command.include?("calibre libvips42t64") }
    assert commands.any? { |command| command.include?("bin/rails db:test:prepare") }
    assert commands.any? { |command| command.include?("kindle_controller_test.rb") &&
      command.include?("library_controller_test.rb") }
  end

  test "paired images use the fork repository and publish both architectures" do
    steps = @jobs.fetch("publish").fetch("steps")
    shelfarr_meta = steps.find { |step| step["id"] == "shelfarr" }
    companion_meta = steps.find { |step| step["id"] == "companion" }
    builds = steps.select { |step| step.fetch("name", "").start_with?("Build and push") }

    assert_equal "ghcr.io/${{ github.repository }}", shelfarr_meta.dig("with", "images")
    assert_equal "ghcr.io/${{ github.repository }}-libation", companion_meta.dig("with", "images")
    [ shelfarr_meta, companion_meta ].each do |step|
      tags = step.dig("with", "tags")
      assert_includes tags, "value=latest"
      assert_includes tags, "type=sha"
      assert_includes tags, "type=ref,event=tag"
    end
    assert_equal [ ".", "./services/libation_companion" ], builds.map { |step| step.dig("with", "context") }
    assert builds.all? { |step| step.dig("with", "push") == true }
    assert builds.all? { |step| step.dig("with", "platforms") == "linux/amd64,linux/arm64" }
    assert_equal "APP_VERSION=${{ github.ref_type == 'tag' && github.ref_name || '0.0.0' }}",
      builds.last.dig("with", "build-args")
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

  test "pull request CI retains companion and container validation" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    companion_commands = jobs.fetch("companion").fetch("steps").filter_map { |step| step["run"] }
    filesystem_commands = jobs.fetch("filesystem-contracts").fetch("steps").filter_map { |step| step["run"] }
    container_build = jobs.fetch("container").fetch("steps").find do |step|
      step["name"] == "Build Shelfarr image"
    end

    assert companion_commands.any? { |command| command.include?("dotnet restore") && command.include?("--locked-mode") }
    assert companion_commands.any? { |command| command.include?("dotnet format") && command.include?("--verify-no-changes") }
    assert companion_commands.any? { |command| command.include?("dotnet test") && command.include?("--no-restore") }
    assert companion_commands.any? { |command| command.include?("container-smoke.sh") }
    assert companion_commands.any? { |command| command.include?("docker info") }
    assert filesystem_commands.any? { |command| command.include?("cifs-utils") }
    assert filesystem_commands.any? { |command| command.include?("cifs-smoke.sh") }
    # CIFS contracts run independently of quality in the parallel CI workflow.
    refute jobs.fetch("filesystem-contracts").key?("needs")
    assert_includes jobs.dig("filesystem-contracts", "strategy", "matrix", "runner"), "ubuntu-24.04-arm"
    assert_includes jobs.fetch("container").fetch("needs"), "filesystem-contracts"
    assert_equal false, container_build.dig("with", "push")
  end

  test "parallel quality jobs install their own native and integration dependencies" do
    workflow = YAML.safe_load_file(Rails.root.join(".github/workflows/ci.yml"), aliases: true)
    jobs = workflow.fetch("jobs")
    quality = jobs.fetch("quality")
    steps = quality.fetch("steps")
    matrix = quality.dig("strategy", "matrix", "include")
    packages = matrix.to_h do |entry|
      [ entry.fetch("check"), entry.fetch("packages").split ]
    end

    assert_equal %w[coverage static system], packages.keys.sort
    packages.each_value { |entries| assert_includes entries, "libvips42t64" }
    assert_includes packages.fetch("coverage"), "iptables"
    assert_includes packages.fetch("coverage"), "ffmpeg"
    assert_includes packages.fetch("coverage"), "calibre"
    refute_includes packages.fetch("static"), "calibre"
    refute_includes packages.fetch("system"), "calibre"

    install = steps.find { |step| step["name"] == "Install native dependencies" }
    assert_equal "${{ matrix.packages }}", install.dig("env", "NATIVE_PACKAGES")
    assert_includes install.fetch("run"), '"${packages[@]}"'

    verify = steps.find { |step| step["name"] == "Verify job dependencies" }
    assert_includes verify.fetch("run"), 'require "vips"'
    assert_includes verify.fetch("run"), "google-chrome"
    assert_includes verify.fetch("run"), "chromedriver"
    %w[ebook-convert ffmpeg ffprobe ip6tables].each do |executable|
      assert_includes verify.fetch("run"), executable
    end
    db = steps.find { |step| step["name"] == "Prepare test database" }
    assert_nil db["if"], "static checks also load Rails through the SkippedTest cop"
    assert_equal "bin/rails db:test:prepare", db.fetch("run")
    assert_equal "bin/quality push ${{ matrix.check }}",
      steps.find { |step| step["name"] == "Run quality check" }.fetch("run")

    filesystem = jobs.fetch("filesystem-contracts").fetch("steps")
    assert filesystem.any? { |step| step.fetch("run", "").include?("cifs-utils libvips42t64") }
    assert filesystem.any? { |step| step.fetch("run", "").include?("docker info") }
    assert filesystem.any? { |step| step.fetch("run", "").include?("mount.cifs") }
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

  test "release build helper image remains pinned" do
    steps = @jobs.fetch("publish").fetch("steps")
    qemu = steps.find { |step| step["name"] == "Set up QEMU" }
    assert_match %r{\Atonistiigi/binfmt:[^@]+@sha256:[0-9a-f]{64}\z}, qemu.dig("with", "image")
    assert_equal "arm64", qemu.dig("with", "platforms")
  end
end
