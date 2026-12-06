#!/usr/bin/env ruby
# frozen_string_literal: true

Encoding.default_external = Encoding::UTF_8

# Shared ES256 JWT helper for App Store Connect API v1 scripts.
# Converts OpenSSL's ASN.1 DER ECDSA signature into the 64-byte raw (r || s)
# representation required by RFC 7515 / App Store Connect (`ES256`).

require 'base64'
require 'json'
require 'openssl'
require 'tmpdir'

module AppStoreConnectJWT
  module_function

  def base64url(bytes)
    Base64.urlsafe_encode64(bytes, padding: false)
  end

  def der_to_raw_ecdsa(der_sig)
    asn1 = OpenSSL::ASN1.decode(der_sig)
    r = asn1.value[0].value.to_s(2).rjust(32, "\x00")[-32, 32]
    s = asn1.value[1].value.to_s(2).rjust(32, "\x00")[-32, 32]
    r + s
  end

  def raw_ecdsa_to_der(raw_sig)
    raise "Expected 64-byte raw ECDSA signature, got #{raw_sig.bytesize}" unless raw_sig.bytesize == 64

    r = OpenSSL::BN.new(raw_sig.byteslice(0, 32), 2)
    s = OpenSSL::BN.new(raw_sig.byteslice(32, 32), 2)
    OpenSSL::ASN1::Sequence.new([OpenSSL::ASN1::Integer.new(r), OpenSSL::ASN1::Integer.new(s)]).to_der
  end

  def generate(issuer_id:, key_id:, key_path:, now: Time.now.to_i, ttl: 600)
    header = { alg: 'ES256', kid: key_id, typ: 'JWT' }
    payload = {
      iss: issuer_id,
      iat: now,
      exp: now + ttl,
      aud: 'appstoreconnect-v1'
    }
    signing_input = "#{base64url(JSON.generate(header))}.#{base64url(JSON.generate(payload))}"
    pkey = OpenSSL::PKey.read(File.read(key_path))
    der = pkey.sign(OpenSSL::Digest.new('SHA256'), signing_input)
    "#{signing_input}.#{base64url(der_to_raw_ecdsa(der))}"
  end

  def run_self_test!
    Dir.mktmpdir('hc-asc-jwt-') do |dir|
      ec = OpenSSL::PKey::EC.generate('prime256v1')
      key_path = File.join(dir, 'AuthKey_TEST123456.p8')
      File.write(key_path, ec.to_pem, perm: 0o600)

      token = generate(issuer_id: 'issuer-uuid-1', key_id: 'TEST123456', key_path: key_path, now: 1_700_000_000)
      parts = token.split('.')
      raise "Expected 3 JWT segments, got #{parts.length}" unless parts.length == 3

      header = JSON.parse(Base64.urlsafe_decode64(parts[0]))
      payload = JSON.parse(Base64.urlsafe_decode64(parts[1]))
      raw_sig = Base64.urlsafe_decode64(parts[2])

      raise "Unexpected JWT header: #{header.inspect}" unless header == { 'alg' => 'ES256', 'kid' => 'TEST123456', 'typ' => 'JWT' }
      raise "Unexpected JWT payload: #{payload.inspect}" unless payload == {
        'iss' => 'issuer-uuid-1',
        'iat' => 1_700_000_000,
        'exp' => 1_700_000_600,
        'aud' => 'appstoreconnect-v1'
      }

      der_sig = raw_ecdsa_to_der(raw_sig)
      verified = ec.verify(OpenSSL::Digest.new('SHA256'), der_sig, "#{parts[0]}.#{parts[1]}")
      raise 'Generated ES256 signature failed cryptographic verification' unless verified
    end
    puts 'ci/asc_jwt.rb self-test passed.'
  end
end

if $PROGRAM_NAME == __FILE__ && ARGV.include?('--self-test')
  AppStoreConnectJWT.run_self_test!
end
