import RewriteCert.Certificates

/-! Prints the axioms behind the results; `run.sh` fails on any unexpected one. -/

#print axioms RewriteCert.evalStraightLine_encode
#print axioms RewriteCert.check_sound
#print axioms RewriteCert.check_sound_in_context
#print axioms RewriteCert.certify_sound
#print axioms RewriteCert.Certificates.square_identity
#print axioms RewriteCert.Certificates.mul_to_shl_means
