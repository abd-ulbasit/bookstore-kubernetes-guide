package quota

import "time"

// Window returns the billing window that contains now: start is included, end
// is not. Before sign-up it returns the first window.
func Window(signedUp, now time.Time) (start, end time.Time) {
	signedUp, now = signedUp.UTC(), now.UTC()
	months := (now.Year()-signedUp.Year())*12 + int(now.Month()-signedUp.Month())
	if boundary(signedUp, months).After(now) {
		months--
	}
	months = max(months, 0)
	return boundary(signedUp, months), boundary(signedUp, months+1)
}

// boundary is the start of the window `months` after sign-up.
func boundary(signedUp time.Time, months int) time.Time {
	return signedUp.AddDate(0, months, 0)
}
